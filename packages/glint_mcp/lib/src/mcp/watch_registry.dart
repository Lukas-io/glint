import 'dart:async';

import '../../observability.dart';
import '../media/host_tools.dart' show PhaseReporter;
import '../../semantic.dart' show SemanticScene;
import 'app_news.dart';
import 'session.dart';
import 'ux_lint.dart';
import 'watch_conditions.dart';
import 'watch_events.dart';
import 'watch_observation.dart';

/// One registered watch: conditions on one app, or alert conditions on every attached app, any of which fires it.
class Watch {
  Watch({
    required this.id,
    required this.label,
    required this.app,
    required this.conditions,
    required this.once,
    required this.timeoutMs,
  })  : allApps = app == null,
        createdAt = DateTime.now();

  final String id;
  final String? label;

  /// The app watched; null for a watch over every attached app, which takes alert conditions only.
  AppSession? app;
  final bool allApps;

  /// Waiting for its app to be attached again; [app] is then the attachment that went away.
  bool parked = false;
  final List<ArmedCondition> conditions;
  final bool once;
  final int timeoutMs;
  final DateTime createdAt;
  Timer? deadline;
  bool ended = false;
  int matches = 0;

  /// What the watch watches, for replies and events.
  String get target => app?.label ?? 'all apps';

  DateTime get expiresAt => createdAt.add(Duration(milliseconds: timeoutMs));

  bool get needsScene => conditions.any((c) => c.readsScene);
}

/// The errors watcher every Flutter attach starts by itself.
class _Auto {
  _Auto(this.alerts);

  final StreamSubscription<AppAlert> alerts;
  final Set<String> said = {};
  bool http = false;
  int events = 0;
  int screens = 0;
}

/// What `watch op:add` registered, and what already fired while it was being armed.
class WatchAdded {
  WatchAdded(this.watch, this.firedNow, this.observation, this.readNote, [this.alertNotes = const []]);

  final Watch watch;
  final List<Map<String, Object?>> firedNow;
  final WatchObservation? observation;

  /// Why the first read of the app failed, when it did; the watch keeps trying.
  final String? readNote;

  /// Alert sources that cannot be read, such as HTTP profiling of one app.
  final List<String> alertNotes;
}

/// The watches of one glint session: evaluates them in the background and writes each event to [events].
class WatchRegistry {
  WatchRegistry(this._session, {String? dir, int? ownPid})
      : events = WatchEventLog(dir: dir ?? '${resolveDataDir()}/watch', ownPid: ownPid);

  static const maxWatches = 20;
  static const maxEventsPerWatch = 200;

  /// Screen text events the automatic watch writes, counted apart so they never use up its error limit.
  static const maxScreenEvents = 50;
  static const defaultTimeoutMs = 30 * 60 * 1000;
  static const maxTimeoutMs = 6 * 60 * 60 * 1000;
  static const _logGap = Duration(seconds: 1);
  static const _baselineLimit = Duration(seconds: 6);

  final GlintSession _session;
  final WatchEventLog events;
  final Map<String, Watch> _watches = {};
  final Map<AppSession, _Poller> _pollers = {};
  int _nextId = 1;

  static const autoId = 'auto';
  final Map<AppSession, _Auto> _autos = {};
  final Set<String> _autoOff = {};
  final Expando<bool> _claimed = Expando();
  final List<String> _resumed = [];

  /// The apps the automatic watcher covers now.
  List<AppSession> get autoWatched => _autos.keys.toList();

  bool autoCovers(AppSession app) => _autos.containsKey(app);

  /// Whether [app]'s automatic watcher stopped writing errors at its event limit.
  bool autoFull(AppSession app) => (_autos[app]?.events ?? 0) >= maxEventsPerWatch;

  /// Turns the automatic watcher back on for [app], with a fresh event limit.
  void restoreAuto(AppSession app) {
    _autoOff.remove(_identity(app));
    if (autoFull(app)) _stopAuto(app);
    _startAuto(app);
  }

  static String _identity(AppSession app) => '${app.id}|${app.bundleId ?? app.package ?? ''}';

  /// Starts the automatic watcher and resumes waiting watches, once attach knows which app [app] is.
  void identified(AppSession app) {
    if (app.deviceMode) return;
    _startAuto(app);
    for (final w in _watches.values.toList()) {
      if (w.parked && _sameApp(w.app!, app)) _resume(w, app);
    }
  }

  /// Ids of the watches resumed since the last call.
  List<String> takeResumed() {
    final ids = [..._resumed];
    _resumed.clear();
    return ids;
  }

  /// Turns the automatic watcher off for [app] and its relaunches; false when it was not on.
  bool cancelAuto(AppSession app) {
    if (!_autos.containsKey(app)) return false;
    _autoOff.add(_identity(app));
    _stopAuto(app);
    return true;
  }

  void _startAuto(AppSession app) {
    if (_autos.containsKey(app) || _autoOff.contains(_identity(app))) return;
    events.open();
    final auto = _autos[app] = _Auto(app.alerts.listen((a) => scheduleMicrotask(() => _onAuto(app, a))));
    unawaited(app.httpFailures.alreadyOn().then((on) async {
      if (!on || !identical(_autos[app], auto)) return;
      auto.http = true;
      await app.httpFailures.acquire(enable: false);
    }));
  }

  void _stopAuto(AppSession app) {
    final auto = _autos.remove(app);
    if (auto == null) return;
    auto.alerts.cancel();
    if (auto.http) app.httpFailures.release(enabled: false);
  }

  void _onAuto(AppSession app, AppAlert alert) {
    final auto = _autos[app];
    if (auto == null || _claimed[alert] == true || alert.group == AlertKind.disconnected) return;
    final screen = alert.group == AlertKind.screen;
    if (alert.group != AlertKind.terminated) {
      if (auto.events >= maxEventsPerWatch || (screen && auto.screens >= maxScreenEvents)) return;
      if (screen || AlertKind.errorKinds.contains(alert.group)) {
        final summary = '${alert.fields['summary'] ?? alert.matched}';
        final key = '${app.news.run}|${AppNews.keyOf(summary, alert.fields['location'] as String?)}';
        if (!auto.said.add(key)) return;
      }
      screen ? auto.screens++ : auto.events++;
    }
    final full = alert.group != AlertKind.terminated && auto.events >= maxEventsPerWatch;
    _emit({
      'watch': autoId,
      'kind': 'match',
      'alert': alert.name,
      'matched': alert.matched,
      'app': app.label,
      'device': app.id,
      ...alert.fields,
    });
    if (screen && auto.screens == maxScreenEvents) {
      _emit({
        'watch': autoId,
        'kind': 'note',
        'detail': 'no more screen text events after $maxScreenEvents; app errors are still written',
        'app': app.label,
        'device': app.id,
      });
    }
    if (full) {
      _emit({
        'watch': autoId,
        'kind': 'ended',
        'reason': 'eventLimit',
        'detail': 'stopped after $maxEventsPerWatch events; watch op:add id:"$autoId" starts it again',
        'app': app.label,
        'device': app.id,
      });
    }
  }

  static bool _sameApp(AppSession before, AppSession now) {
    if (before.id != now.id) return false;
    final bundle = before.bundleId != null && now.bundleId != null;
    final package = before.package != null && now.package != null;
    if (package && before.package != now.package) return false;
    return bundle ? before.bundleId == now.bundleId : package;
  }

  void _park(Watch watch) {
    watch.parked = true;
    final app = watch.app!;
    for (final c in watch.conditions) {
      c.logSubscription?.cancel();
      _unlisten(c, app);
    }
    _retirePoller(app);
  }

  void _resume(Watch watch, AppSession app) {
    watch
      ..app = app
      ..parked = false;
    for (final c in watch.conditions) {
      c.requireSight();
      if (c.spec is LogCondition) c.logSubscription = app.appLogs.onEntry.listen((e) => _onLog(watch, c, e));
      if (c.spec is AlertsCondition) unawaited(_listen(watch, c, app));
    }
    if (watch.needsScene) _pollers.putIfAbsent(app, () => _Poller(this, app));
    _resumed.add(watch.id);
  }

  /// Ends the watches on [app] because the agent detached it.
  void detached(AppSession app) {
    _stopAuto(app);
    for (final w in _watches.values.toList()) {
      if (identical(w.app, app)) end(w, 'detached', detail: '${app.label} was detached');
    }
  }

  /// Forwards each event to the client as a logging notification; wired by the server.
  void Function(Map<String, Object?> event)? notifier;

  List<Watch> get active => _watches.values.toList();

  Watch? byId(String id) => _watches[id];

  /// Time between scene reads while the app answers.
  Duration get tick => const Duration(milliseconds: 1500);

  /// Why watches on [app] are not being read right now, null when they are.
  String? holdReason(AppSession app) => _pollers[app]?.holdReason;

  /// The route the last scene read of [app] showed.
  String? routeOf(AppSession app) => _pollers[app]?.last?.route;

  /// Registers a watch on [app], or on every attached app and every app attached later when [app] is null (alert conditions only).
  Future<WatchAdded> add(
    AppSession? app, {
    required List<WatchCondition> conditions,
    required String? label,
    required bool once,
    required int timeoutMs,
    void Function(int elapsedSec, String phase)? progress,
  }) async {
    events.open();
    final watch = Watch(
      id: 'w${_nextId++}',
      label: label,
      app: app,
      conditions: [for (final c in conditions) ArmedCondition(c)],
      once: once,
      timeoutMs: timeoutMs,
    );
    _watches[watch.id] = watch;
    watch.deadline = Timer(Duration(milliseconds: timeoutMs), () {
      end(watch, 'timeout', detail: 'nothing matched within ${_span(Duration(milliseconds: timeoutMs))}');
    });
    final pending = <Future<String?>>[];
    var waitsOnHttp = false;
    for (final c in watch.conditions) {
      if (c.spec is LogCondition) {
        c.logSubscription = app!.appLogs.onEntry.listen((entry) => _onLog(watch, c, entry));
      }
      if (c.spec case AlertsCondition(:final wantsHttp)) {
        waitsOnHttp = waitsOnHttp || wantsHttp;
        final targets = app != null ? [app] : _alertable(_session.apps);
        for (final target in targets) {
          pending.add(_listen(watch, c, target));
        }
      }
    }
    final settled = waitsOnHttp
        ? await PhaseReporter(progress)
            .during('starting HTTP profiling on ${pending.length} app(s)', () => Future.wait(pending))
        : await Future.wait(pending);
    final notes = [
      for (final note in settled)
        if (note != null) note,
    ];
    final fromSeq = events.lastSeq;
    String? note;
    WatchObservation? seen;
    if (watch.needsScene) {
      final poller = _pollers.putIfAbsent(app!, () => _Poller(this, app));
      await poller.readNow().timeout(_baselineLimit, onTimeout: () {});
      note = poller.holdReason;
      seen = poller.last;
    }
    return WatchAdded(watch, events.since(fromSeq, watch: watch.id), seen, note, notes);
  }

  static List<AppSession> _alertable(Iterable<AppSession> apps) => [
        for (final a in apps)
          if (!a.deviceMode) a,
      ];

  Future<String?> _listen(Watch watch, ArmedCondition condition, AppSession app) async {
    final spec = condition.spec as AlertsCondition;
    if (condition.alertSubscriptions.containsKey(app)) return null;
    condition.alertSubscriptions[app] = app.alerts.listen((alert) => _onAlert(watch, condition, app, alert));
    if (!spec.wantsHttp) return null;
    condition.httpHeld.add(app);
    final note = await app.httpFailures.acquire();
    return note == null ? null : 'http alerts for ${app.label} are unavailable: $note';
  }

  void _unlisten(ArmedCondition condition, AppSession app) {
    condition.alertSubscriptions.remove(app)?.cancel();
    if (condition.httpHeld.remove(app)) app.httpFailures.release();
  }

  /// Starts every all-apps alert watch on [app], which was just attached.
  void appAttached(AppSession app) {
    if (app.deviceMode) return;
    for (final watch in _watches.values.toList()) {
      if (!watch.allApps || watch.ended) continue;
      for (final c in watch.conditions) {
        if (c.spec is! AlertsCondition) continue;
        unawaited(_listen(watch, c, app).then((note) {
          if (note != null && !watch.ended) {
            _emit({
              'watch': watch.id,
              if (watch.label != null) 'label': watch.label,
              'kind': 'note',
              'detail': note,
              'app': app.label,
              'device': app.id,
            });
          }
        }));
      }
    }
  }

  /// Ends [id]; false when no such watch is active.
  bool cancel(String id) {
    final watch = _watches[id];
    if (watch == null) return false;
    end(watch, 'cancelled', detail: 'cancelled by the agent');
    return true;
  }

  int cancelAll({AppSession? app}) {
    final targets = [
      for (final w in _watches.values)
        if (app == null || identical(w.app, app)) w,
    ];
    for (final w in targets) {
      end(w, 'cancelled', detail: 'cancelled by the agent');
    }
    return targets.length;
  }

  /// Holds every watch on [app], which went away, until the same app is attached again; all-apps watches just stop listening to it.
  void appDropped(AppSession app) {
    _stopAuto(app);
    for (final w in _watches.values.toList()) {
      if (identical(w.app, app)) {
        if (app.bundleId == null && app.package == null) {
          end(w, 'detached', detail: '${app.label} was detached');
        } else {
          _park(w);
        }
      } else if (w.allApps) {
        for (final c in w.conditions) {
          _unlisten(c, app);
        }
      }
    }
  }

  /// Ends everything and removes the events file when it is empty; called as glint exits.
  void close() {
    autoWatched.forEach(_stopAuto);
    for (final w in _watches.values.toList()) {
      end(w, 'shutdown', detail: 'glint is shutting down');
    }
    for (final p in _pollers.values) {
      p.stop();
    }
    _pollers.clear();
    events.close();
  }

  void end(Watch watch, String reason, {String? detail, bool announce = true}) {
    if (watch.ended) return;
    watch.ended = true;
    watch.deadline?.cancel();
    for (final c in watch.conditions) {
      c.logSubscription?.cancel();
      for (final app in c.alertSubscriptions.keys.toList()) {
        _unlisten(c, app);
      }
    }
    _watches.remove(watch.id);
    if (announce) {
      _emit({
        'watch': watch.id,
        if (watch.label != null) 'label': watch.label,
        'kind': 'ended',
        'reason': reason,
        if (detail != null) 'detail': detail,
        'matches': watch.matches,
        'app': watch.target,
        if (watch.app != null) 'device': watch.app!.id,
      });
    }
    if (watch.app != null) _retirePoller(watch.app!);
  }

  List<Watch> _sceneWatches(AppSession app) => [
        for (final w in _watches.values)
          if (identical(w.app, app) && !w.parked && w.needsScene) w,
      ];

  void _retirePoller(AppSession app) {
    if (_sceneWatches(app).isNotEmpty) return;
    _pollers.remove(app)?.stop();
  }

  void _fire(
    Watch watch,
    ArmedCondition condition,
    String matched, {
    AppSession? app,
    WatchObservation? before,
    WatchObservation? now,
    Map<String, Object?> extra = const {},
  }) {
    if (watch.ended) return;
    watch.matches++;
    final source = app ?? watch.app!;
    final appeared = now?.appearedSince(before);
    final route = now?.route ?? (watch.allApps ? null : routeOf(source));
    final last = watch.once || watch.matches >= maxEventsPerWatch;
    _emit({
      'watch': watch.id,
      if (watch.label != null) 'label': watch.label,
      'kind': 'match',
      'condition': condition.spec.describe,
      'matched': matched,
      if (route != null) 'route': route,
      'app': source.label,
      'device': source.id,
      ...extra,
      if (appeared != null && appeared.texts.isNotEmpty) 'appeared': appeared.texts,
      if (appeared != null && appeared.ids.isNotEmpty) 'appearedIds': appeared.ids,
      if (appeared != null && appeared.more > 0) 'appearedMore': appeared.more,
      if (last) 'final': true,
    });
    _endAfterMatch(watch);
  }

  void _endAfterMatch(Watch watch) {
    if (watch.once) {
      end(watch, 'matched', announce: false);
    } else if (watch.matches >= maxEventsPerWatch) {
      end(watch, 'eventLimit', detail: 'stopped after $maxEventsPerWatch events; add the watch again to keep going');
    }
  }

  void _fireLint(Watch watch, ArmedCondition condition, LintFinding finding, {int notListed = 0}) {
    if (watch.ended) return;
    watch.matches++;
    final last = watch.once || watch.matches >= maxEventsPerWatch;
    _emit({
      'watch': watch.id,
      if (watch.label != null) 'label': watch.label,
      'kind': 'lint',
      'condition': condition.spec.describe,
      'matched': notListed > 0 ? '${finding.summary} (+$notListed more ${finding.rule} not listed)' : finding.summary,
      if (finding.route.isNotEmpty) 'route': finding.route,
      'app': watch.target,
      ...finding.toJson(),
      if (notListed > 0) 'notListed': notListed,
      if (last) 'final': true,
    });
    _endAfterMatch(watch);
  }

  void _fireLintError(Watch watch, ArmedCondition condition, LintProblem problem) {
    if (watch.ended) return;
    watch.matches++;
    final last = watch.matches >= maxEventsPerWatch;
    _emit({
      'watch': watch.id,
      if (watch.label != null) 'label': watch.label,
      'kind': 'lintError',
      'condition': condition.spec.describe,
      'matched':
          'lint ${problem.partial ? 'partly blind' : problem.retrying ? 'paused' : 'stopped'}: ${problem.detail}',
      'app': watch.target,
      'errorKind': problem.errorKind.name,
      'detail': problem.detail,
      'retrying': problem.retrying,
      if (problem.partial) 'partial': true,
      'nextSteps': problem.nextSteps,
      if (last) 'final': true,
    });
    if (last) _endAfterMatch(watch);
  }

  void _emitLint(List<_LintResult> results) {
    for (final r in results) {
      final problem = r.outcome.problem;
      if (problem != null) {
        _fireLintError(r.watch, r.condition, problem);
      }
      final lastOfRule = {for (final f in r.outcome.fresh) f.rule: f};
      for (final f in r.outcome.fresh) {
        final notListed = identical(lastOfRule[f.rule], f) ? r.outcome.hidden[f.rule] ?? 0 : 0;
        _fireLint(r.watch, r.condition, f, notListed: notListed);
      }
      r.outcome.commit();
    }
  }

  void _onLog(Watch watch, ArmedCondition condition, AppLogEntry entry) {
    final spec = condition.spec as LogCondition;
    if (watch.ended || !entry.mentions(spec.pattern.hasMatch)) return;
    final now = DateTime.now();
    final lastHit = condition.lastLogHit;
    if (lastHit != null && now.difference(lastHit) < _logGap) {
      condition.suppressedLogHits++;
      return;
    }
    condition.lastLogHit = now;
    final suppressed = condition.suppressedLogHits;
    condition.suppressedLogHits = 0;
    _fire(watch, condition, _logLine(entry), extra: {if (suppressed > 0) 'suppressed': suppressed});
  }

  void _onAlert(Watch watch, ArmedCondition condition, AppSession app, AppAlert alert) {
    final spec = condition.spec as AlertsCondition;
    if (watch.ended || !spec.kinds.contains(alert.group)) return;
    _claimed[alert] = true;
    _fire(watch, condition, alert.matched, app: app, extra: {'alert': alert.name, ...alert.fields});
  }

  void _evaluate(AppSession app, WatchObservation? before, WatchObservation now) {
    for (final w in _sceneWatches(app)) {
      for (final c in w.conditions) {
        if (w.ended) break;
        final hit = c.check(before, now);
        if (hit != null) _fire(w, c, hit.matched, before: before, now: now, extra: hit.extra);
      }
    }
  }

  void _emit(Map<String, Object?> fields) {
    final event = events.append(fields);
    try {
      notifier?.call(event);
    } on Object {
      // the file is the delivery channel; a failed notification loses nothing
    }
  }

  static String _logLine(AppLogEntry entry) {
    final first = maskForReply(entry.content.trimLeft().split('\n').first.trimRight());
    return first.length > 200 ? '${first.substring(0, 199)}…' : first;
  }

  static String _span(Duration d) {
    if (d.inHours >= 1) return '${d.inHours} h${d.inMinutes % 60 == 0 ? '' : ' ${d.inMinutes % 60} min'}';
    if (d.inMinutes >= 1) return '${d.inMinutes} min';
    return '${d.inSeconds} s';
  }

  /// How long is left before [watch] times out, for replies.
  static String timeLeft(Watch watch) {
    final left = watch.expiresAt.difference(DateTime.now());
    return left.isNegative ? '0 s' : _span(left);
  }

  /// [timeoutMs] as a short span, for replies.
  static String span(int timeoutMs) => _span(Duration(milliseconds: timeoutMs));
}

typedef _LintResult = ({Watch watch, ArmedCondition condition, LintOutcome outcome});

typedef _SceneRead = ({WatchObservation seen, SemanticScene? scene});

/// Reads one app's scene on a timer for every watch on it, backing off while the app cannot answer.
class _Poller {
  _Poller(this._registry, this.app) {
    _schedule();
  }

  static const _readLimit = Duration(seconds: 20);
  static const _lintProbeLimit = Duration(seconds: 15);
  static const _maxDelay = Duration(seconds: 30);

  final WatchRegistry _registry;
  final AppSession app;
  Timer? _timer;
  Future<void>? _running;
  bool _stopped = false;
  int _failures = 0;
  WatchObservation? last;
  final _lints = Expando<LintWatcher>();
  Future<void>? _lintRunning;

  /// Why the last read did not happen or failed; null while reads work.
  String? holdReason;

  Duration get _delay {
    if (_failures == 0) return _registry.tick;
    final scaled = _registry.tick * (1 << (_failures > 5 ? 5 : _failures));
    return scaled > _maxDelay ? _maxDelay : scaled;
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }

  void _schedule() {
    _timer?.cancel();
    if (_stopped) return;
    _timer = Timer(_delay, readNow);
  }

  /// One read and evaluation now, after any read already running.
  Future<void> readNow() async {
    while (_running != null) {
      await _running;
    }
    if (_stopped) return;
    final run = _read().catchError((Object e) => _hold('$e'.split('\n').first));
    _running = run;
    try {
      await run;
    } finally {
      _running = null;
    }
    _schedule();
  }

  void _hold(String reason) {
    holdReason = reason;
    _failures++;
  }

  Future<void> _read() async {
    final watches = _registry._sceneWatches(app);
    if (watches.isEmpty) return;
    final texts = <String>{};
    final ids = <String>{};
    for (final w in watches) {
      for (final c in w.conditions) {
        if (c.spec case ShownCondition(:final text, :final glintId)) {
          if (text != null) texts.add(text);
          if (glintId != null) ids.add(glintId);
        }
      }
    }
    final read = await _observe(texts, ids);
    if (read == null) return;
    if (_stopped) {
      await _release(read.scene);
      return;
    }
    final before = last;
    last = read.seen;
    _registry._evaluate(app, before, read.seen);
    _handOff(read);
  }

  List<({Watch watch, ArmedCondition condition, LintWatcher watcher})> _lintTargets() => [
        for (final w in _registry._sceneWatches(app))
          for (final c in w.conditions)
            if (c.spec case final LintCondition spec)
              if (!(_lints[c] ??= LintWatcher(spec)).disabled) (watch: w, condition: c, watcher: _lints[c]!),
      ];

  void _handOff(_SceneRead read) {
    final scene = read.scene;
    if (scene == null) return;
    if (_stopped || _lintRunning != null || _lintTargets().isEmpty) {
      unawaited(_release(scene));
      return;
    }
    _lintRunning = _lintStep(scene, read.seen).whenComplete(() => _lintRunning = null);
  }

  Future<void> _release(SemanticScene? scene) async {
    if (scene == null) return;
    try {
      await scene.sourceScene.dispose();
    } on Object {
      return;
    }
  }

  Future<void> _lintStep(SemanticScene scene, WatchObservation seen) async {
    try {
      final runtime = app.runtime;
      final targets = _lintTargets();
      if (runtime == null || targets.isEmpty) return;
      final probe = runtime.evaluateString(lintProbeExpr, rethrowErrors: true).timeout(_lintProbeLimit);
      probe.ignore();
      final results = <_LintResult>[];
      for (final t in targets) {
        final outcome = await t.watcher.tick(runtime, scene, seen, probe);
        results.add((watch: t.watch, condition: t.condition, outcome: outcome));
      }
      _registry._emitLint(results);
    } on Object {
      return;
    } finally {
      await _release(scene);
    }
  }

  Future<_SceneRead?> _observe(Set<String> texts, Set<String> ids) async {
    if (!app.isLive) {
      _hold('the connection to ${app.label} is down');
      return null;
    }
    if (app.breakpoints.isPaused) {
      _hold('${app.label} is paused at a breakpoint');
      return null;
    }
    if (app.sceneMode == SceneMode.native) {
      final surface = app.nativeSurfaceName;
      if (surface == null) {
        _hold('${app.label} is in the background or the device is locked');
        return null;
      }
      holdReason = null;
      _failures = 0;
      return (seen: (last ?? WatchObservation()).withSurface(surface), scene: null);
    }
    final session = _registry._session;
    final pending = session.withApp(app, () => _readScene(session, texts, ids));
    try {
      final read = await pending.timeout(_readLimit);
      holdReason = null;
      _failures = 0;
      return read;
    } on Object catch (e) {
      unawaited(pending.then((got) => _release(got.scene), onError: (Object _) {}));
      final text = '$e'.split('\n').first;
      _hold(text.length > 120 ? '${text.substring(0, 119)}…' : text);
      return null;
    }
  }

  Future<_SceneRead> _readScene(GlintSession session, Set<String> texts, Set<String> ids) async {
    final source = await session.reader.readSummary();
    try {
      final scene = await session.semanticize(source, detail: SceneDetail.interactive);
      return (seen: WatchObservation.read(scene, texts: texts, ids: ids), scene: scene);
    } on Object {
      await source.dispose();
      rethrow;
    }
  }
}
