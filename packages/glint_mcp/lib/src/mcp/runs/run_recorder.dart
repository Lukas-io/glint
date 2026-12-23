import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../../../interaction.dart';
import '../../../observability.dart';
import '../app_session.dart';
import 'clip_plan.dart';
import 'run_timeline.dart';

/// The helper purpose of a flow's recorder process.
const flowRecorderPurpose = 'flow-recording';

/// Set to `on` to record every flow without passing `record:true` to attach.
const recordEnv = 'GLINT_RECORD';

/// Whether a recording is on for a device, and if not, why.
class RunStatus {
  const RunStatus.on(this.dir, {this.warning})
      : on = true,
        reason = null,
        errorKind = null,
        instead = null;

  const RunStatus.off(this.reason, {this.errorKind, this.instead})
      : on = false,
        dir = null,
        warning = null;

  final bool on;
  final String? dir;
  final String? warning;
  final String? reason;
  final String? errorKind;
  final String? instead;

  Map<String, Object?> toJson() => {
        'on': on,
        if (dir != null) 'dir': dir,
        if (reason != null) 'reason': reason,
        if (errorKind != null) 'errorKind': errorKind,
        if (instead != null) 'instead': instead,
      };
}

enum ClipState { rendering, ready, failed, incomplete, removed }

/// One flow's clip as `session` lists it.
class ClipInfo {
  ClipInfo({required this.name, required this.device, required this.notes});

  final String name;
  final String device;

  /// The markdown page next to the video.
  final String notes;
  ClipState state = ClipState.rendering;
  String? path;
  double? seconds;
  int? bytes;
  String? reason;
  List<String> raw = const [];

  /// Completes when the render ends, whatever its outcome.
  late final Future<void> done;

  String get line => '$name · ${state.name}'
      '${path == null ? '' : ' · ${seconds!.toStringAsFixed(1)} s · ${(bytes! / 1048576).toStringAsFixed(1)} MB · $path'}'
      '${reason == null ? '' : ' · $reason'}'
      '${path == null && raw.isNotEmpty ? ' · raw: ${raw.join(', ')}' : ''}';

  Map<String, Object?> toJson() => {
        'name': name,
        'device': device,
        'state': state.name,
        if (path != null) 'path': path,
        if (seconds != null) 'seconds': double.parse(seconds!.toStringAsFixed(1)),
        if (bytes != null) 'bytes': bytes,
        'notes': notes,
        if (reason != null) 'reason': reason,
        if (raw.isNotEmpty) 'raw': raw,
        if (state == ClipState.failed || state == ClipState.incomplete) ...{
          'errorKind': 'backendToolError',
          'nextSteps': [
            if (raw.isNotEmpty) 'the raw recordings listed in raw are kept',
            'fix what reason names, then run the flow again before calling it verified',
          ],
        },
      };
}

/// Records each attached simulator and renders one short clip per flow under `~/.glint/runs/<run>/<device>/`.
class RunRecorder {
  RunRecorder({String? root, Map<String, String>? environment})
      : root = root ?? '${resolveDataDir()}/runs',
        _environment = environment ?? Platform.environment;

  static const maxBytes = 2 * 1024 * 1024 * 1024;
  static const minFreeBytes = 5 * 1024 * 1024 * 1024;
  static const idleAfter = Duration(minutes: 5);
  static const rotateAfter = Duration(minutes: 10);
  static const _tick = Duration(seconds: 5);
  static const _clockJump = Duration(seconds: 3);
  static const _renderLimit = Duration(minutes: 10);
  static final _restartLimit = SimctlRecording.stopLimit + const Duration(seconds: 15);

  final String root;
  final Map<String, String> _environment;
  late final String _run = '${_stamp(DateTime.now())}-$pid';

  final Map<String, _DeviceRecorder> _devices = {};

  /// Devices attach turned recording off for, so the environment default leaves them off.
  final Set<String> declined = {};

  /// Devices whose recording stopped because the app went away, so the next attach starts it again.
  final Set<String> interrupted = {};

  /// Why recording last failed to start, by device.
  final Map<String, RunStatus> lastFailure = {};
  final List<ClipInfo> clips = [];
  final List<Map<String, Object?>> _telemetry = [];
  Future<void> _renders = Future.value();
  final Set<_DeviceRecorder> _finishing = {};
  Future<void>? _closing;
  bool _exiting = false;

  bool get onByDefault => const {
        'on',
        '1',
        'true',
      }.contains(_environment[recordEnv]?.toLowerCase());

  bool isRecording(String deviceId) => _devices.containsKey(deviceId);

  bool get recordingAny => _devices.isNotEmpty;

  String? dirFor(String deviceId) => _devices[deviceId]?.dir.path;

  /// Turns recording on for [app]'s device with a first flow called [name]; a failure is returned, never thrown.
  Future<RunStatus> start(AppSession app, {String? name}) async {
    final status = await _start(app, name: name);
    if (status.on) {
      forget(app.id);
    } else {
      lastFailure[app.id] = status;
    }
    return status;
  }

  /// Drops what is remembered about [deviceId] once the caller no longer expects it to record.
  void forget(String deviceId) {
    interrupted.remove(deviceId);
    lastFailure.remove(deviceId);
  }

  Future<RunStatus> _start(AppSession app, {String? name}) async {
    final refused = _refusal(app);
    if (refused != null) return refused;
    final existing = _devices[app.id];
    if (existing != null) {
      existing.app = app;
      return RunStatus.on(existing.dir.path);
    }
    final device = app.device as IosSimulator;
    if (await _bridgeRefusal(device.bridgePath) case final unable?) return unable;
    try {
      final dir = Directory('$root/$_run/${_safe(app.id)}')..createSync(recursive: true);
      for (final d in [root, '$root/$_run', dir.path]) {
        await runBounded(
          'chmod',
          ['700', d],
          timeout: const Duration(seconds: 5),
          phase: 'securing the runs folder',
        );
      }
      await _prune();
      final rec = _DeviceRecorder(app, dir)..flow = _Flow(name);
      _devices[app.id] = rec;
      final error = await rec.locked(() => _startSegment(rec));
      if (error != null) {
        _devices.remove(app.id);
        return notStarted(app.id, error);
      }
      rec.watchdog = Timer.periodic(_tick, (_) => _watch(rec));
      return RunStatus.on(dir.path);
    } on Object catch (e) {
      _devices.remove(app.id);
      return RunStatus.off(
        'could not start recording: ${redactSecrets('$e')}',
        errorKind: 'backendToolError',
        instead: 'check $root is writable, then attach record:true',
      );
    }
  }

  /// Why a recorder on [deviceId] did not start, with what to do about it.
  static RunStatus notStarted(String deviceId, String error) => SimctlRecording.isStuck(deviceId)
      ? RunStatus.off(
          error,
          errorKind: 'deviceBusy',
          instead: 'wait a minute, or shutdown_sim and attach device:"$deviceId", then attach record:true',
        )
      : RunStatus.off(
          error,
          errorKind: 'backendToolError',
          instead: 'stop other screen recordings of this simulator, then attach record:true',
        );

  /// Asks the bridge for its `clip` usage, since an older one would record every flow and render none.
  static Future<RunStatus?> _bridgeRefusal(String bridge) async {
    String? why;
    try {
      final r = await Zone.root.run(
        () => runBounded(bridge, ['clip'], timeout: const Duration(seconds: 10), phase: 'checking clip rendering'),
      );
      if ('${r.stderr}'.contains('unknown command')) why = 'the glint-iossim at $bridge is too old to render clips';
    } on Object {
      why = 'there is no runnable glint-iossim at $bridge to render clips';
    }
    if (why == null) return null;
    return RunStatus.off(
      why,
      errorKind: 'unsupportedToolchain',
      instead: 'run `swift build` in glint_mcp/native/ios_sim_bridge (or use a released glint), '
          'restart glint, then attach record:true',
    );
  }

  RunStatus? _refusal(AppSession app) {
    if (app.observeOnly) {
      return const RunStatus.off(
        'observe:true means a person is using this device, so it is not recorded',
        errorKind: 'observeOnly',
        instead: 'attach without observe once nobody else is using the device',
      );
    }
    final gap = app.device.abilities.gaps[Ability.flowRecording];
    if (gap != null) {
      return RunStatus.off(
        gap.reason,
        errorKind: 'notOnThisDevice',
        instead: gap.instead,
      );
    }
    final claim = DeviceClaims().heldByOther(app.id);
    if (claim != null) {
      return RunStatus.off(
        'another glint session holds this device (${claim.describe}), and only the holder records',
        errorKind: 'deviceClaimed',
        instead: 'attach your own device with record:true',
      );
    }
    return null;
  }

  /// Restarts a stopped or old recording before a call that acts; returns a warning when it cannot, and never blocks the call.
  Future<String?> beforeCall(AppSession? app) async {
    final rec = app == null ? null : _devices[app.id];
    if (rec == null) return null;
    rec.app = app!;
    rec.lastCall = DateTime.now();
    try {
      final error = await _keepRecording(rec).timeout(_restartLimit);
      return error == null ? null : 'not recording this call: $error';
    } on CallAbandoned {
      rethrow;
    } on Object catch (e) {
      return 'not recording this call: ${e is TimeoutException ? 'the recorder is still busy' : redactSecrets('$e')}';
    }
  }

  Future<String?> _keepRecording(_DeviceRecorder rec) => rec.locked(() async {
        if (rec.paused) return null;
        if (rec.slept(_clockJump) case final slept?) await _endAfterSleep(rec, slept);
        final live = rec.live;
        if (live != null && !live.dead && DateTime.now().difference(live.segment.from) < rotateAfter) return null;
        return CallProgress.during('restarting the flow recording', key: 'restart_recording', () async {
          await _endSegment(rec);
          final error = await _startSegment(rec);
          if (error != null) rec.flow.incomplete ??= 'the recording could not restart';
          return error;
        });
      });

  /// Adds a finished call, its touches and any new app errors to the current flow.
  void note(
    AppSession? app, {
    required String tool,
    required bool acted,
    Map<String, Object?>? args,
    String? errorKind,
    required DateTime start,
  }) {
    final rec = app == null ? null : _devices[app.id];
    if (rec == null) return;
    try {
      _record(rec, app!, tool: tool, acted: acted, args: args, errorKind: errorKind, start: start);
    } on Object {
      rec.flow.incomplete ??= 'a step could not be noted';
    }
  }

  void _record(
    _DeviceRecorder rec,
    AppSession app, {
    required String tool,
    required bool acted,
    required Map<String, Object?>? args,
    required String? errorKind,
    required DateTime start,
  }) {
    rec.app = app;
    final now = DateTime.now();
    rec.lastCall = now;
    if (typedText(tool, args) case final typed?) rec.typed.add(typed);
    if (const {
      'batch',
      'record',
      'attach',
      'session',
      'config',
      'telemetry',
      'report_issue',
    }.contains(tool)) {
      return;
    }
    final kind = tool == 'wait_for' || tool == 'wait_for_settle'
        ? RunEventKind.wait
        : acted
            ? RunEventKind.action
            : RunEventKind.call;
    _add(
      rec,
      RunEvent(
        at: start,
        kind: kind,
        ms: now.difference(start).inMilliseconds,
        tool: tool,
        target: runTarget(tool, args),
        errorKind: errorKind,
      ),
    );
    if (!app.showTouches) {
      for (final record in app.touchLog.between(start, now)) {
        for (final finger in record.fingers) {
          rec.flow.touches.add((
            at: record.at,
            points: [
              for (final p in finger) [p.x, p.y, p.ms],
            ],
          ));
        }
      }
    }
    if (kind == RunEventKind.action) rec.lastActionEnd = now;
    _noteErrors(rec);
    _save(rec);
  }

  /// Ends the current clip on every recording device and starts one called [name], or an unnamed one; `error` says why a new recording did not start.
  Future<({List<ClipInfo> clips, String? error})> nextFlow(String? name) async {
    final clips = <ClipInfo>[];
    String? failure;
    for (final rec in _devices.values.toList()) {
      await rec.locked(() async {
        try {
          await _endSegment(rec);
          if (_finishFlow(rec) case final clip?) clips.add(clip);
          rec.flow = _Flow(name);
          rec.paused = false;
          final error = await _startSegment(rec);
          if (error == null) return;
          rec.flow.incomplete = 'the recording did not start: $error';
          failure = error;
        } on Object catch (e) {
          failure = redactSecrets('$e');
        }
      });
    }
    return (clips: clips, error: failure);
  }

  /// Stops recording [deviceId] and renders its last clip; [gone] marks it incomplete because the device went away.
  Future<List<ClipInfo>> finish(String deviceId, {bool gone = false, String? lost}) async {
    final rec = _devices.remove(deviceId);
    if (rec == null) return const [];
    rec.watchdog?.cancel();
    _finishing.add(rec);
    try {
      return await rec.locked(() async {
        final why = lost ?? (gone ? 'the device went away while recording' : null);
        if (why != null) rec.flow.incomplete = why;
        await _endSegment(rec);
        final clip = _finishFlow(rec);
        return [if (clip != null) clip];
      });
    } on Object {
      return const [];
    } finally {
      _finishing.remove(rec);
    }
  }

  /// Ends the recording of an app that is gone and could not be attached again.
  Future<List<ClipInfo>> interrupt(String deviceId) async {
    if (!isRecording(deviceId)) return const [];
    interrupted.add(deviceId);
    return finish(deviceId, lost: 'the app went away while recording');
  }

  /// Stops the recording of [deviceId] so something else can record the display.
  Future<void> pause(String deviceId) async {
    final rec = _devices[deviceId];
    if (rec == null) return;
    await rec.locked(() async {
      rec.paused = true;
      try {
        await _endSegment(rec);
      } on Object {
        rec.flow.incomplete ??= 'a recording was lost';
      }
    });
  }

  Future<String?> resume(String deviceId) async {
    final rec = _devices[deviceId];
    if (rec == null) return null;
    return rec.locked(() async {
      rec.paused = false;
      _add(
        rec,
        RunEvent(
          at: DateTime.now(),
          kind: RunEventKind.gap,
          text: 'the record tool was using the display',
        ),
      );
      final error = await _startSegment(rec, note: 'record tool ran');
      return error == null ? null : 'flow recording did not restart: $error';
    });
  }

  /// Finalises every raw recording and leaves rendering to the next start; every exit path waits on the same run of it.
  Future<void> closeForExit() => _closing ??= _close();

  Future<void> _close() async {
    _exiting = true;
    final open = _devices.values.toList();
    _devices.clear();
    await Future.wait([
      for (final rec in _finishing.toList()) rec.locked(() async {}),
      for (final rec in open)
        rec.locked(() async {
          rec.watchdog?.cancel();
          await _endSegment(rec);
          _noteErrors(rec);
          if (_worthAClip(rec.flow)) {
            _save(rec);
          } else {
            _discard(rec.flow, rec.manifest);
          }
        }),
    ]);
  }

  /// Waits for the given clips to finish rendering, telling the running call what it waits on.
  Future<void> waitFor(List<ClipInfo> waiting) => waiting.isEmpty
      ? Future.value()
      : CallProgress.during(
          'rendering ${waiting.length} clip(s)',
          () => Future.wait([for (final c in waiting) c.done]),
          key: 'render_clip',
        );

  /// The local usage fields for one call: whether it was recorded, and one finished render, in buckets only.
  Map<String, Object?> usageFields(String? deviceId) => {
        'recording': deviceId != null && isRecording(deviceId) ? 'on' : 'off',
        if (_telemetry.isNotEmpty) ..._telemetry.removeAt(0),
      };

  /// Renders, or marks as lost, the flows a glint that is gone left behind.
  Future<void> recover() async {
    final base = Directory(root);
    if (!base.existsSync()) return;
    for (final file in base.listSync(recursive: true).whereType<File>()) {
      final name = file.uri.pathSegments.last;
      if (!name.startsWith('.flow-') || !name.endsWith('.json')) continue;
      try {
        final j = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
        final owner = (j['pid'] as num).toInt();
        if (owner == pid || Process.runSync('kill', ['-0', '$owner']).exitCode == 0) continue;
        file.writeAsStringSync(jsonEncode({...j, 'pid': pid}));
        final flow = _Flow.fromJson(j);
        for (final s in flow.segments.where((s) => s.to == null)) {
          final raw = File(s.path);
          s.to = raw.existsSync() ? raw.lastModifiedSync() : s.from;
          flow.incomplete ??= 'glint exited while recording';
        }
        flow.segments.removeWhere((s) => !File(s.path).existsSync());
        _render(
          flow,
          dir: file.parent,
          manifest: file,
          device: j['device'] as String,
          bridge: resolveIosBridgePath(null),
          scale: (j['scale'] as num).toDouble(),
        );
      } on Object {
        continue;
      }
    }
  }

  Future<String?> _startSegment(_DeviceRecorder rec, {String? note}) async {
    if (_exiting) return 'glint is exiting';
    if (_refusal(rec.app) case final refused?) return refused.reason;
    final free = await _freeBytes(rec.dir.path);
    if (free != null && free < minFreeBytes) {
      return 'only ${(free / (1 << 30)).toStringAsFixed(1)} GB free; recording needs 5 GB';
    }
    final path = '${rec.dir.path}/.raw-${DateTime.now().microsecondsSinceEpoch}.mp4';
    try {
      final recording = await Zone.root.run(
        () => SimctlRecording.start(
          udid: rec.app.id,
          path: path,
          purpose: flowRecorderPurpose,
        ),
      );
      final segment = RunSegment(path, recording.startedAt, note: note);
      final live = _Live(recording, segment);
      unawaited(recording.exited.then((_) => live.dead = !live.stopping));
      rec.live = live;
      rec.flow.segments.add(segment);
      rec.slept(_clockJump);
      _save(rec);
      return null;
    } on BackendToolError catch (e) {
      return e.stderr.isEmpty ? 'simctl could not record' : redactSecrets(e.stderr);
    } on BackendFailure catch (e) {
      return e.detail;
    } on Object catch (e) {
      return redactSecrets('$e');
    }
  }

  Future<void> _endSegment(_DeviceRecorder rec, {String? why}) async {
    final live = rec.live;
    if (live == null) return;
    final settled = rec.lastActionEnd?.add(const Duration(milliseconds: 800));
    final wait = settled?.difference(DateTime.now()) ?? Duration.zero;
    if (wait > Duration.zero && why == null) await Future<void>.delayed(wait);
    final died = live.dead;
    live.stopping = true;
    live.segment.to ??= DateTime.now();
    rec.live = null;
    rec.app.errors.flush();
    if (died) rec.flow.incomplete ??= 'the recorder stopped early (device shut down or gone)';
    try {
      await Zone.root.run(live.recording.stop);
    } on Object catch (e) {
      rec.flow.incomplete ??= e is BackendFailure ? '${e.detail} (${live.segment.path})' : 'a recording was lost';
      rec.flow.segments.remove(live.segment);
    }
    if (why != null) {
      _add(
        rec,
        RunEvent(at: DateTime.now(), kind: RunEventKind.gap, text: why),
      );
    }
    _noteErrors(rec);
    _save(rec);
  }

  void _watch(_DeviceRecorder rec) {
    final live = rec.live;
    if (live == null) return;
    final slept = rec.slept(_clockJump);
    final idle = DateTime.now().difference(rec.lastCall) > idleAfter && CallProgress.inFlight == 0;
    if (slept == null && !idle) return;
    unawaited(rec.locked(() async {
      if (!identical(rec.live, live)) return;
      if (slept != null) return _endAfterSleep(rec, slept);
      await _endSegment(rec, why: 'recording stopped after ${idleAfter.inMinutes} idle minutes');
    }));
  }

  Future<void> _endAfterSleep(_DeviceRecorder rec, Duration slept) {
    rec.live?.segment.to = DateTime.now().subtract(slept);
    return _endSegment(rec, why: 'the Mac slept for about ${slept.inSeconds} s');
  }

  void _add(_DeviceRecorder rec, RunEvent event) {
    rec.flow.events.add(event);
    try {
      File('${rec.dir.path}/timeline.jsonl').writeAsStringSync(
        '${jsonEncode({'flow': rec.flow.name, ...event.toJson()})}\n',
        mode: FileMode.append,
      );
    } on FileSystemException {
      rec.flow.incomplete ??= 'the timeline could not be written';
    }
  }

  void _noteErrors(_DeviceRecorder rec) {
    final feed = rec.app.errors;
    if (!identical(feed, rec.feed)) {
      rec.feed = feed;
      rec.errorSeq = 0;
    }
    final errors = feed.all.where((e) => e.seq > rec.errorSeq && !e.lastSeen.isBefore(rec.flow.startedAt));
    for (final e in errors) {
      _add(
        rec,
        RunEvent(
          at: e.lastSeen,
          kind: e.library == 'screen' ? RunEventKind.screenText : RunEventKind.error,
          text: maskTyped(redactSecrets(e.line), rec.typed),
        ),
      );
    }
    rec.errorSeq = feed.lastSeq;
  }

  void _save(_DeviceRecorder rec) {
    try {
      _writeAtomically(
        rec.manifest,
        jsonEncode({
          'pid': pid,
          'device': rec.app.id,
          'scale': rec.scale,
          ...rec.flow.toJson(),
        }),
      );
    } on FileSystemException {
      rec.flow.incomplete ??= 'the run folder could not be written';
    }
  }

  ClipInfo? _finishFlow(_DeviceRecorder rec) {
    _noteErrors(rec);
    _save(rec);
    final device = rec.app.device;
    return _render(
      rec.flow,
      dir: rec.dir,
      manifest: rec.manifest,
      device: rec.app.id,
      bridge: device is IosSimulator ? device.bridgePath : null,
      scale: rec.scale,
    );
  }

  static bool _worthAClip(_Flow flow) =>
      flow.name != null || flow.events.any((e) => e.kind == RunEventKind.action || e.kind == RunEventKind.error);

  static void _discard(_Flow flow, File manifest) {
    for (final s in flow.segments) {
      _delete(File(s.path));
    }
    _delete(manifest);
  }

  /// Queues the clip for [flow], or drops an unnamed flow that did nothing.
  ClipInfo? _render(
    _Flow flow, {
    required Directory dir,
    required File manifest,
    required String device,
    required String? bridge,
    required double scale,
  }) {
    if (!_worthAClip(flow)) {
      _discard(flow, manifest);
      return null;
    }
    dir.createSync(recursive: true);
    final base = _nextName(dir, flow.name);
    final clip = ClipInfo(
      name: base,
      device: device,
      notes: '${dir.path}/$base.md',
    );
    clips.add(clip);
    File(clip.notes).writeAsStringSync('');
    final job = _renders.then(
      (_) => _renderNow(flow, clip, dir, manifest, bridge, scale),
    );
    _renders = job.catchError((Object _) {});
    clip.done = _renders;
    return clip;
  }

  Future<void> _renderNow(
    _Flow flow,
    ClipInfo clip,
    Directory dir,
    File manifest,
    String? bridge,
    double scale,
  ) async {
    if (_exiting) return _delete(File(clip.notes));
    final watch = Stopwatch()..start();
    final title = flow.name ?? 'unnamed';
    final video = '${dir.path}/${clip.name}.mp4';
    final tmp = File('${dir.path}/${clip.name}.tmp.mp4');
    final plan = File('${dir.path}/.${clip.name}.plan.json');
    ClipResult? result;
    String? problem;
    try {
      flow.segments.removeWhere(
        (s) => !File(s.path).existsSync() || s.seconds <= 0,
      );
      if (flow.segments.isEmpty) {
        problem = 'nothing was recorded';
      } else if (bridge == null || !File(bridge).existsSync()) {
        problem = 'glint-iossim is not built';
      } else {
        plan.writeAsStringSync(
          jsonEncode(
            clipPlanJson(
              title: title,
              scale: scale,
              segments: flow.segments,
              events: flow.events,
              touches: flow.touches,
            ),
          ),
        );
        final r = await Zone.root.run(
          () => runBounded(
            bridge,
            ['clip', plan.path, tmp.path],
            timeout: _renderLimit,
            phase: 'rendering a clip',
          ),
        );
        if (r.exitCode == 0) {
          result = ClipResult.fromJson(
            jsonDecode('${r.stdout}'.trim().split('\n').last) as Map<String, Object?>,
          );
          tmp.renameSync(video);
          if (result.skipped > 0) flow.incomplete ??= '${result.skipped} recording(s) could not be read';
        } else {
          final why = '${r.stderr}'.trim();
          problem = why.contains('unknown command') ? 'this glint-iossim is too old to render; rebuild it' : why;
        }
      }
    } on Object catch (e) {
      problem = '$e';
    }
    if (_exiting && result == null) return _delete(File(clip.notes));
    _delete(plan);
    _delete(tmp);
    final reasons = [if (flow.incomplete != null) flow.incomplete!, if (problem != null) redactSecrets(problem)];
    clip.reason = reasons.isEmpty ? null : reasons.join('; ');
    clip.state = result == null
        ? (flow.segments.isEmpty ? ClipState.incomplete : ClipState.failed)
        : (flow.incomplete == null ? ClipState.ready : ClipState.incomplete);
    if (result != null) {
      clip
        ..path = video
        ..seconds = result.seconds
        ..bytes = File(video).lengthSync();
    } else {
      clip.raw = [for (final s in flow.segments) s.path];
    }
    File(clip.notes).writeAsStringSync(
      runMarkdown(
        title: title,
        video: '${clip.name}.mp4',
        segments: flow.segments,
        events: flow.events,
        clip: result,
        incomplete: flow.incomplete,
        failed: result == null ? clip.reason : null,
      ),
    );
    if (result != null) {
      for (final s in flow.segments) {
        _delete(File(s.path));
      }
    }
    _delete(manifest);
    _telemetry.add({
      'clip_outcome': clip.state.name,
      if (clip.seconds != null) 'clip_length': _bucket(clip.seconds!, const [10, 30, 60, 180], 's'),
      if (clip.bytes != null) 'clip_size': _bucket(clip.bytes! / 1048576, const [5, 20, 80], 'MB'),
      'clip_render': _bucket(
          watch.elapsedMilliseconds / 1000,
          const [
            2,
            10,
            30,
            120,
          ],
          's'),
    });
    if (_telemetry.length > 20) _telemetry.removeAt(0);
    await _prune();
  }

  /// Removes the oldest runs, then this run's oldest finished clips, until all fit in [maxBytes].
  Future<void> _prune() async {
    final base = Directory(root);
    if (!base.existsSync()) return;
    try {
      final runs = base.listSync().whereType<Directory>().toList()..sort((a, b) => a.path.compareTo(b.path));
      final sizes = {
        for (final run in runs)
          run.path: run.listSync(recursive: true).whereType<File>().fold<int>(0, (n, f) => n + _length(f.path)),
      };
      var total = sizes.values.fold<int>(0, (a, b) => a + b);
      for (final run in runs) {
        if (total <= maxBytes) break;
        final name = run.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        final owner = int.tryParse(name.split('-').last);
        if (name == _run || (owner != null && Process.runSync('kill', ['-0', '$owner']).exitCode == 0)) continue;
        run.deleteSync(recursive: true);
        total -= sizes[run.path]!;
      }
      _pruneOwnClips(total);
    } on FileSystemException {
      return;
    }
  }

  void _pruneOwnClips(int total) {
    final finished = [
      for (final c in clips)
        if (c.state != ClipState.rendering && (c.path != null || c.raw.isNotEmpty)) c,
    ];
    for (final clip in finished.take(math.max(0, finished.length - 1))) {
      if (total <= maxBytes) return;
      final files = [if (clip.path case final path?) path, ...clip.raw];
      total -= files.fold<int>(0, (n, path) => n + _length(path));
      for (final path in files) {
        _delete(File(path));
      }
      clip
        ..state = ClipState.removed
        ..path = null
        ..seconds = null
        ..bytes = null
        ..raw = const []
        ..reason = 'removed to keep recordings under 2 GB';
    }
  }

  static int _length(String path) {
    final file = File(path);
    return file.existsSync() ? file.lengthSync() : 0;
  }

  static Future<int?> _freeBytes(String path) async {
    try {
      final r = await Zone.root.run(
        () => runBounded(
          'df',
          ['-Pk', path],
          timeout: const Duration(seconds: 5),
          phase: 'checking free disk',
        ),
      );
      final columns = '${r.stdout}'.trim().split('\n').last.split(RegExp(r'\s+'));
      final kilobytes = columns.length > 3 ? int.tryParse(columns[3]) : null;
      return kilobytes == null ? null : kilobytes * 1024;
    } on Object {
      return null;
    }
  }

  /// `NN-slug`, numbered after the clips already in [dir].
  static String _nextName(Directory dir, String? name) {
    var highest = 0;
    for (final f in dir.listSync()) {
      final m = RegExp(r'^(\d+)-').firstMatch(f.uri.pathSegments.last);
      if (m != null && int.parse(m[1]!) > highest) highest = int.parse(m[1]!);
    }
    return '${'${highest + 1}'.padLeft(2, '0')}-${slug(name ?? 'unnamed')}';
  }

  /// [name] as a file name: lower-case letters, digits and dashes, at most 40 long.
  static String slug(String name) {
    final s = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    if (s.isEmpty) return 'flow';
    return s.length <= 40 ? s : s.substring(0, 40).replaceAll(RegExp(r'-+$'), '');
  }

  static String _safe(String id) => id.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '_');

  static String _stamp(DateTime t) =>
      t.toIso8601String().substring(0, 19).replaceAll(RegExp(r'[-:]'), '').replaceFirst('T', '-');

  static String _bucket(num value, List<int> limits, String unit) {
    for (final limit in limits) {
      if (value <= limit) return 'le$limit$unit';
    }
    return 'gt${limits.last}$unit';
  }

  static void _writeAtomically(File file, String content) {
    final tmp = File('${file.path}.tmp')..writeAsStringSync(content);
    tmp.renameSync(file.path);
  }

  static void _delete(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      return;
    }
  }
}

/// The flow being recorded: what happened and which raw files hold it.
class _Flow {
  _Flow(this.name, {DateTime? startedAt}) : startedAt = startedAt ?? DateTime.now();

  factory _Flow.fromJson(Map<String, Object?> j) {
    final flow = _Flow(
      j['name'] as String?,
      startedAt: DateTime.fromMillisecondsSinceEpoch(
        (j['startedAt'] as num).toInt(),
      ),
    )..incomplete = j['incomplete'] as String?;
    flow.segments.addAll(
      (j['segments'] as List).cast<Map<String, Object?>>().map(
            RunSegment.fromJson,
          ),
    );
    flow.events.addAll(
      (j['events'] as List).cast<Map<String, Object?>>().map(RunEvent.fromJson),
    );
    for (final t in (j['touches'] as List).cast<Map<String, Object?>>()) {
      flow.touches.add((
        at: DateTime.fromMillisecondsSinceEpoch((t['at'] as num).toInt()),
        points: [for (final p in t['points'] as List) (p as List).cast<num>()],
      ));
    }
    return flow;
  }

  final String? name;
  final DateTime startedAt;
  final List<RunSegment> segments = [];
  final List<RunEvent> events = [];
  final List<RunTouch> touches = [];
  String? incomplete;

  Map<String, Object?> toJson() => {
        'name': name,
        'startedAt': startedAt.millisecondsSinceEpoch,
        if (incomplete != null) 'incomplete': incomplete,
        'segments': [for (final s in segments) s.toJson()],
        'events': [for (final e in events) e.toJson()],
        'touches': [
          for (final t in touches) {'at': t.at.millisecondsSinceEpoch, 'points': t.points},
        ],
      };
}

class _Live {
  _Live(this.recording, this.segment);
  final SimctlRecording recording;
  final RunSegment segment;
  bool stopping = false;
  bool dead = false;
}

class _DeviceRecorder {
  _DeviceRecorder(this.app, this.dir)
      : feed = app.errors,
        errorSeq = app.errors.lastSeq;

  AppSession app;
  final Directory dir;
  _Flow flow = _Flow(null);
  final Set<String> typed = {};
  _Live? live;
  bool paused = false;
  Timer? watchdog;
  DateTime lastCall = DateTime.now();
  DateTime _wall = DateTime.now();
  final Stopwatch _awake = Stopwatch()..start();
  Duration _awakeAt = Duration.zero;
  DateTime? lastActionEnd;
  FlutterErrorFeed feed;
  int errorSeq;
  Future<void> _tail = Future.value();

  /// Device pixels per point, which sizes the drawn touches; device mode reports 1, so assume a 3x phone there.
  double get scale => app.device.devicePixelRatio > 1 ? app.device.devicePixelRatio : 3;

  File get manifest => File('${dir.path}/.flow-${flow.startedAt.microsecondsSinceEpoch}.json');

  /// How long the Mac slept since the last check, when that is more than [atLeast]; the stopwatch stops during sleep.
  Duration? slept(Duration atLeast) {
    final now = DateTime.now();
    final jump = now.difference(_wall) - (_awake.elapsed - _awakeAt);
    _wall = now;
    _awakeAt = _awake.elapsed;
    return jump > atLeast ? jump : null;
  }

  /// Runs [body] after the earlier recorder changes on this device.
  Future<T> locked<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}
