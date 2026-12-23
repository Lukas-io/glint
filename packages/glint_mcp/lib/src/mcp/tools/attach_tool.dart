import 'dart:async';
import 'dart:io';
import 'dart:math' show min;

import 'package:dart_mcp/server.dart';
import 'package:vm_service/vm_service.dart' show VM;

import '../../../interaction.dart';
import '../../../observability.dart';
import '../../../perception.dart';
import '../../../runtime.dart';
import '../../../semantic.dart';
import '../envelope.dart';
import '../session.dart';
import '../tool.dart';
import '../tool_args.dart';
import '../xctest_start.dart';
import '../update_notice.dart';
import '../watch_registry.dart' show WatchRegistry;

/// How long attach waits for a runner start before replying; a warm start is up well inside it.
const nativeRunnerGrace = Duration(seconds: 3);
const nativeRunnerPending = 'pending';

/// `attach` — connect to a Flutter app's VM and bind the device it's actually
/// running on. Every argument is optional: glint discovers the app, derives the
/// platform from the VM, correlates the app to its real simulator (so it picks
/// the right one even with several booted), and reports device + app identity,
/// capabilities, and screen context in one reply.
class AttachTool extends GlintTool {
  const AttachTool({this.claims});

  /// Attaching never changes an app already attached, so an observe-only active app may attach another.
  @override
  bool changesDevice(Map<String, Object?> args) => false;

  /// Which devices other glint sessions drive; a fresh [DeviceClaims] when null.
  final DeviceClaims? claims;

  /// `app` here means "which app to attach/switch to", not call routing.
  @override
  bool get routesByApp => false;

  @override
  Tool get definition => Tool(
        name: 'attach',
        description:
            'Connect to a running Flutter debug app; call once first. All args optional: with none, glint finds the app, its platform and the exact device it runs on. A `device` that does not host the app is refused. With nothing running it lists earlier launches to start from. The reply carries device and app identity, hardwareButtons, screen and the input setup. Attaching a second app pools it; re-attaching by `app` or `device` switches instantly. A Flutter attach reports new app errors, and error text shown on screen, in every reply and starts watch "auto".',
        inputSchema: ObjectSchema(
          properties: {
            'app': Schema.string(
              description: 'App to attach or switch to: display name, package, bundle '
                  'id, or the simulator name it runs on. Matches running apps '
                  'and already-attached ones.',
            ),
            'vmUri': Schema.string(
              description: 'VM service URI, e.g. ws://127.0.0.1:1234/abc=/ws. Omit to '
                  'auto-discover the running app.',
            ),
            'platform': Schema.string(
              description: 'ios | android. Omit to derive from the VM.',
            ),
            'mode': Schema.string(
              description: 'flutter | device | auto (default). device = drive the sim '
                  'with no Flutter app.',
            ),
            'device': Schema.string(
              description:
                  'iOS simulator UDID, Android serial or AVD name (booted when not running). Omit to use the device the app runs on. A device from the "no app running" list starts its app there.',
            ),
            'launch': Schema.string(
              description:
                  'Flutter project folder to build and run, or an installed app id (bundle id or package) to reopen in seconds without a rebuild; one already running on an iOS simulator is brought to the front and attached.',
            ),
            'iosBridgePath': Schema.string(
              description: 'Path to compiled `glint-iossim` binary. iOS only.',
            ),
            'camera': Schema.string(
              description:
                  'webcam: when attach boots an AVD by name, its front camera is the Mac camera (the built-in one, not a '
                  'Continuity iPhone); the back keeps the AVD\'s own. macOS must allow the emulator to use the camera.',
            ),
            'iosBackend': Schema.string(
              description: 'bridge (default) | xctest: where simulator input goes. xctest sends it through '
                  "glint's XCUITest runner, built once per Xcode. Either way get_scene reads native screens and "
                  'system alerts through that runner (started in the background), unless config iosNativeRunner is false. '
                  'iOS simulator.',
            ),
            'input': Schema.string(
              description: 'auto | app | device: where gestures go. app = inside the Flutter app; device = real '
                  'touches (system prompts, keyboards, other apps too); auto = app first, device for the rest. '
                  'Default auto. Replies say which in data.input.',
            ),
            'iosInput': Schema.string(
              description:
                  "auto (default) | dtuhid | indigo: the simulator's real-touch transport; auto picks dtuhid where Xcode ships it.",
            ),
            'signingTeam': Schema.string(
              description:
                  'Apple team id to sign a physical-iPhone build with, when attach launch: should not choose. iOS phones only.',
            ),
            'androidInput': Schema.string(
              description: "auto (default) | server | adb. server = glint's resident input server. Android only.",
            ),
            'adbPath': Schema.string(
              description: 'adb executable path. Android only.',
            ),
            'returnScene': Schema.bool(
              description: 'Include the first get_scene render. Default false.',
            ),
            'dryRun': Schema.bool(
              description: 'List attachable apps + devices without attaching. '
                  'Default false.',
            ),
            'awaitSettle': Schema.bool(
              description: 'Wait until the UI settles before returning. Default false.',
            ),
            'observe': Schema.bool(
              description:
                  'Attach for reading only, for an app on a device a person is using: get_scene, logs, screenshots, watch and wait_for work; taps, typing, scrolls, hot_reload and anything else that changes the app are refused (observeOnly). Takes no device claim. Default false.',
            ),
            'record': Schema.bool(
              description:
                  'Record the screen and save one short video per flow, idle time cut, touches drawn; the video shows '
                  'whatever is on screen. When testing flows for a reviewer, pass true, then `session op:open '
                  'name:"<flow>"` before each and `op:close` after the last. Not the `record` tool. false stops. '
                  'iOS simulator only. Default off, or on with env GLINT_RECORD=on.',
            ),
            'showTouches': Schema.bool(
              description:
                  'Draw each touch (dot, trail, release ripple) for people watching or recording: in the Flutter '
                  'app, and system-wide on an Android emulator. Omit to keep the current setting (off by default); config key '
                  'showTouches toggles it.',
            ),
          },
        ),
      );

  @override
  Duration callCeiling(GlintSession session, Map<String, Object?> args) =>
      Duration(milliseconds: session.config.launchTimeoutMs) + const Duration(minutes: 8);

  @override
  Future<StructuredResponse> handle(GlintSession session, CallToolRequest request) async {
    final args = request.arguments ?? const <String, Object?>{};
    final showTouches = argBool(args, 'showTouches');
    final observe = argBool(args, 'observe') ?? false;
    var response = await _attach(session, request);
    if (!response.isError && argBool(args, 'dryRun') != true) {
      if (!observe) {
        response = await _showTouches(session, showTouches, response);
      } else if (showTouches != null) {
        response = response.addWarnings(['showTouches is ignored with observe:true: an observed app is never changed']);
      }
      response = await _recording(session, argBool(args, 'record'), response);
      response = _announceWatcher(session, response, observe: observe);
    } else if (response.isError) {
      response = await _endDeadRecordings(session, response);
    }
    if (response.isError || session.updateNoticeShown) return response;
    final notice = updateNotice();
    if (notice == null) return response;
    session.updateNoticeShown = true;
    return response.addWarnings([notice]);
  }

  Future<StructuredResponse> _attach(GlintSession session, CallToolRequest request) async {
    var args = request.arguments ?? const <String, Object?>{};

    // Validate an explicitly-passed platform before any I/O.
    final platformArg = args['platform'] as String?;
    if (platformArg != null && !const {'ios', 'android'}.contains(platformArg)) {
      return StructuredResponse.error(
        summary: 'unknown platform: $platformArg',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: ios, android'],
      );
    }

    final mode = args['mode'] as String?;
    if (mode != null && !const {'flutter', 'device', 'auto'}.contains(mode)) {
      return StructuredResponse.error(
        summary: 'unknown mode: $mode',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: flutter, device, auto'],
      );
    }

    final androidInput = (args['androidInput'] as String?) ?? 'auto';
    if (!const {'auto', 'server', 'adb'}.contains(androidInput)) {
      return StructuredResponse.error(
        summary: 'unknown androidInput: $androidInput',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: auto, server, adb'],
      );
    }
    final iosBackend = (args['iosBackend'] as String?) ?? 'bridge';
    if (!const {'bridge', 'xctest'}.contains(iosBackend)) {
      return StructuredResponse.error(
        summary: 'unknown iosBackend: $iosBackend',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: bridge, xctest'],
      );
    }
    final iosInputArg = (args['iosInput'] as String?) ?? 'auto';
    if (!const {'auto', 'dtuhid', 'indigo', 'flutter'}.contains(iosInputArg)) {
      return StructuredResponse.error(
        summary: 'unknown iosInput: $iosInputArg',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: auto, dtuhid, indigo; where gestures go is input: auto | app | device'],
      );
    }
    final inputArg = args['input'] as String?;
    final launchNotes = <String>[];
    final requestedRoute = InputRoute.parse(inputArg) ?? (iosInputArg == 'flutter' ? InputRoute.app : null);
    if (inputArg != null && InputRoute.parse(inputArg) == null) {
      return StructuredResponse.error(
        summary: 'unknown input: $inputArg',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: auto, app, device'],
      );
    }
    final iosInput = iosInputArg == 'flutter' ? 'auto' : iosInputArg;

    final adbResolved = resolveAdbPath(args['adbPath'] as String?);
    final adbPath = adbResolved ?? 'adb';
    if (adbResolved == null && platformArg == 'android') {
      return _adbMissing();
    }
    final returnScene = argBool(args, 'returnScene') ?? false;
    final observe = argBool(args, 'observe') ?? false;
    final dryRun = argBool(args, 'dryRun') ?? false;
    final awaitSettle = argBool(args, 'awaitSettle') ?? false;
    final discovery = DeviceDiscovery(adbPath: adbPath);

    // One scan powers discovery + identity + the correlation fallback.
    var scan = await discovery.scan();

    // ── dryRun: list what's attachable + launch history and stop ────────────
    if (dryRun) {
      final idleAvds = await _idleAvds(adbPath);
      return StructuredResponse(
        summary: _dryRunSummary(scan, session.attachHistory.load(), idleAvds),
        data: {
          'dryRun': true,
          'apps': [for (final u in scan.vmUris) u.toString()],
          'devices': [for (final d in scan.choices) d.toJson()],
          if (idleAvds.isNotEmpty) 'avds': idleAvds,
          'history': [for (final r in session.attachHistory.load()) r.toJson()],
        },
      );
    }

    // Progress sink for slow work (boot, flutter run) — emits a phase every 15s
    // when the client supplied a progress token.
    final onProgress = _progressSink(session, request);

    final phoneUdid = scan.phoneUdid(args['device'] as String?);
    if (phoneUdid != null) args = {...args, 'device': phoneUdid};

    final vmUriArg = args['vmUri'] as String?;
    final launchPath = (args['launch'] as String?)?.trim();
    if (observe && launchPath != null && launchPath.isNotEmpty) return _observeNeedsRunningApp('launch');
    final avdArg = args['device'] as String?;
    String? avdLead;
    final cameraArg = args['camera'] as String?;
    if (cameraArg != null && cameraArg != 'webcam') {
      return StructuredResponse.error(
        summary: 'unknown camera: $cameraArg',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['pass camera:"webcam" with device:"<AVD name>", or leave camera out'],
      );
    }
    if (avdArg != null && !scan.devices.any((d) => d.id == avdArg) && !avdArg.startsWith('emulator-')) {
      final avds = Avds(adbPath: adbPath);
      if ((await avds.list()).contains(avdArg)) {
        var serial = await avds.runningSerial(avdArg);
        if (serial == null) {
          if (observe) return _observeNeedsRunningApp('boot $avdArg');
          final exe = avds.emulatorPath;
          final webcam = cameraArg == null || exe == null ? null : builtInWebcam(await listWebcams(exe));
          if (cameraArg != null && webcam == null) {
            launchNotes.add('camera:"webcam": the emulator lists no Mac camera, so $avdArg boots with its own camera');
          }
          try {
            serial = await avds.boot(avdArg, webcam: webcam?.id, onProgress: onProgress, notes: launchNotes);
          } on AvdBootError catch (e) {
            return _bootFailure(avdArg, e);
          }
          avdLead =
              'booted $avdArg as $serial${webcam == null ? '' : ' with the Mac camera "${webcam.name}" as its front camera'}';
          scan = await discovery.scan();
        } else {
          try {
            await avds.awaitOnline(serial, avdArg, onProgress: onProgress);
          } on AvdBootError catch (e) {
            return _bootFailure(avdArg, e, running: true);
          }
          avdLead = '$avdArg runs as $serial';
          if (cameraArg != null) {
            launchNotes.add('camera:"webcam" applies only when glint boots the AVD; $avdArg already runs as $serial '
                'with the camera it booted with. Close it and attach again to boot it with the Mac camera');
          }
        }
        args = {...args, 'device': serial};
      }
    }
    final deviceArg = args['device'] as String?;
    if (avdLead != null &&
        launchPath == null &&
        vmUriArg == null &&
        mode != 'flutter' &&
        session.findApp(deviceArg!) == null) {
      final apps = scan.vmUris.isEmpty ? const <RunningApp>[] : await discovery.describeRunningApps(scan);
      if (!apps.any((a) => a.deviceId == deviceArg)) {
        final r = await _attachDeviceMode(session, scan, args, 'android', adbPath, onProgress);
        return r.isError
            ? r
            : _lead(
                r,
                avdLead,
                ['`attach launch:"<project folder or app id>" device:"$deviceArg"` starts your app on it'],
                notes: launchNotes,
              );
      }
    }
    final appArg = (args['app'] as String?)?.trim();

    ({String deviceId, String label, String from, String to})? rebuild;

    // ── 0. Instant switch to an app that is already attached ───────────────
    if (vmUriArg == null && launchPath == null) {
      final key = appArg ?? deviceArg;
      final pooled = key == null ? null : session.findApp(key);
      if (pooled != null &&
          pooled.isLive &&
          pooled.observeOnly == observe &&
          (mode == null || mode == 'auto' || (mode == 'device') == pooled.deviceMode)) {
        final change = _backendChange(pooled, args);
        if (change == null) {
          if (pooled.deviceMode && pooled.device is IosDevice) {
            final woken = await _wakePhone(pooled.device.id, _progressSink(session, request));
            if (woken.error != null) return woken.error!;
          }
          session.activate(pooled);
          return _switched(session, pooled, returnScene: returnScene);
        }
        rebuild = (
          deviceId: pooled.device.id,
          label: pooled.deviceMode ? pooled.device.id : pooled.label,
          from: change.from,
          to: change.to
        );
        if (pooled.deviceMode) {
          final r = await _attachDeviceMode(
              session, scan, {...args, 'device': pooled.device.id}, platformArg, adbPath, onProgress);
          return r.isError ? r : _lead(r, _reattached(rebuild, session.device), const []);
        }
      }
    }

    // ── Device mode: explicit ───────────────────────────────────────────────
    if (mode == 'device') {
      return _attachDeviceMode(session, scan, args, platformArg, adbPath, onProgress);
    }

    // ── 1. Resolve the VM service URI: explicit project path, arg, discovery,
    //       a device-selected relaunch, or — nothing running — the offer.
    final Uri vmUri;
    // Set when we launched — pins device resolution past the stale pre-launch scan.
    String? launchedDeviceId;
    String? openedAppId;
    String? frontedAppId;
    if (launchPath != null && looksLikeAppId(launchPath)) {
      final r = await _openInstalled(session, scan, launchPath, deviceArg, platformArg, adbResolved, onProgress);
      if (r.error != null) return r.error!;
      vmUri = r.vmUri!;
      launchedDeviceId = r.deviceId;
      if (r.reopened) {
        openedAppId = launchPath;
      } else {
        frontedAppId = launchPath;
      }
    } else if (launchPath != null && launchPath.isNotEmpty) {
      final r = await _launchPath(
          session, scan, launchPath, deviceArg, platformArg, onProgress, launchNotes, args['signingTeam'] as String?);
      if (r.error != null) return r.error!;
      vmUri = r.vmUri!;
      launchedDeviceId = r.deviceId;
    } else if (vmUriArg != null) {
      vmUri = Uri.parse(vmUriArg);
    } else if (scan.vmUris.length == 1 && appArg == null && deviceArg == null) {
      vmUri = scan.vmUris.single;
    } else if (scan.vmUris.isNotEmpty) {
      final running = await discovery.describeRunningApps(scan);
      final picked = _pickRunning(running, appArg: appArg, deviceArg: deviceArg);
      if (picked.app == null) {
        final goneFrom = running.every((r) => r.deviceId != deviceArg) ? deviceArg : null;
        return _selection(picked.reason!, scan,
            running: running,
            session: session,
            onDevice: deviceArg,
            leadSteps: goneFrom == null ? const [] : _relaunchSteps(session, goneFrom));
      }
      vmUri = picked.app!.vmUri;
    } else if (deviceArg != null) {
      // Nothing running, but a specific device was selected — start its
      // remembered app on it.
      if (observe) return _observeNeedsRunningApp('start the remembered app on $deviceArg');
      final rec = _historyForDevice(session, deviceArg);
      if (rec?.projectDir == null) {
        return _offerLaunch(session, scan,
            prefix: 'no app running on $deviceArg and no launchable history '
                'for it');
      }
      final platform = _platformFromName(rec!.platform) ?? _platformFromArg(platformArg) ?? DevicePlatform.ios;
      final r = await _launchProject(session,
          projectDir: rec.projectDir!,
          deviceId: deviceArg,
          platform: platform,
          notes: launchNotes,
          signingTeam: args['signingTeam'] as String?,
          onProgress: onProgress,
          osVersion: scan.phoneOsVersion(deviceArg));
      if (r.error != null) return r.error!;
      vmUri = r.vmUri!;
      launchedDeviceId = deviceArg;
    } else {
      // Nothing running and no choice made — offer the history, don't dead-end.
      return _offerLaunch(session, scan);
    }

    // ── 2. Connect a probe runtime to read platform + viewport ──────────────
    final probe = VmServiceRuntime();
    NativeRunnerStart? nativeStart;
    try {
      await probe.attach(vmUri);
    } on RuntimeUnresponsiveError catch (e) {
      return _unresponsiveApp(scan, vmUri, e, adbPath);
    } on Object catch (e) {
      return StructuredResponse.error(
        summary: 'could not connect to VM service at $vmUri',
        errorKind: GlintErrorKind.internal,
        detail: '$e',
        nextSteps: const [
          'confirm the app is running in debug mode',
          'the vmUri changes on each app restart — re-discover by calling '
              'attach with no vmUri',
        ],
      );
    }

    try {
      // ── 3. Read the VM once: platform + Dart version ──────────────────────
      final VM vm;
      try {
        vm = await probe.rawService.getVM().timeout(
              VmServiceRuntime.callTimeout,
              onTimeout: () => throw RuntimeUnresponsiveError('getVM', VmServiceRuntime.callTimeout),
            );
      } on RuntimeUnresponsiveError catch (e) {
        return await _unresponsiveApp(scan, vmUri, e, adbPath);
      }
      final pausedAt = await _pausedIsolate(probe);
      final platform = _platformFromArg(platformArg) ?? _platformFromOs(vm.operatingSystem);
      if (platform == DevicePlatform.android && adbResolved == null) {
        return _adbMissing();
      }
      if (platform == null) {
        return StructuredResponse.error(
          summary: 'could not determine platform from the VM '
              '(operatingSystem: ${vm.operatingSystem ?? "unknown"})',
          errorKind: GlintErrorKind.invalidArgument,
          nextSteps: const ['pass platform explicitly: ios | android'],
        );
      }

      // ── 4. Correlate the app to the device it's actually running on ────────
      final link = await discovery.correlate(vmUri, platform);

      // ── 5. Resolve the device id ──────────────────────────────────────────
      // A just-launched device is treated like an explicit choice.
      final deviceArg = launchedDeviceId ?? (args['device'] as String?);
      final String deviceId;
      if (deviceArg != null) {
        if (link != null && link.deviceId != deviceArg) {
          return StructuredResponse.error(
            summary: 'device $deviceArg does not host this app',
            errorKind: GlintErrorKind.invalidArgument,
            detail: 'the app at $vmUri runs on ${link.deviceId}'
                '${link.appName != null ? " (${link.appName})" : ""} — '
                'attaching to $deviceArg would send taps to the wrong device',
            nextSteps: [
              ..._relaunchSteps(session, deviceArg),
              'only if you mean to drive ${link.deviceId}: pass device:"${link.deviceId}"',
            ],
          );
        }
        deviceId = deviceArg;
      } else if (link != null) {
        deviceId = link.deviceId; // correct even with several sims booted
      } else {
        final candidates = scan.devicesFor(platform);
        if (candidates.isEmpty) {
          return StructuredResponse.error(
            summary: 'no booted ${platform.name} device found',
            errorKind: GlintErrorKind.targetNotFound,
            nextSteps: [
              'boot an ${platform.name} '
                  '${platform == DevicePlatform.ios ? "simulator" : "emulator"}, '
                  'then call attach',
              'or pass device explicitly',
            ],
          );
        }
        if (candidates.length > 1) {
          return _selection(
            'multiple booted ${platform.name} devices and the app could not be '
            'correlated — re-call attach with one device',
            scan,
          );
        }
        deviceId = candidates.single.id;
      }

      BootedDevice? info;
      for (final d in scan.choices) {
        if (d.id == deviceId) {
          info = d;
          break;
        }
      }

      // ── 6. Build the device target (+ iOS bridge preflight, viewport) ─────
      final warnings = <String>[
        ...launchNotes,
        if (pausedAt != null)
          session.apps.any((a) => a.vmUri == vmUri && a.breakpoints.isPaused)
              ? 'the UI isolate is paused ($pausedAt) at a glint breakpoint; `breakpoint op:resume` resumes it'
              : 'the UI isolate is paused ($pausedAt) in a debugger; resume it there (or `breakpoint op:resume force:true` if the user asked)',
      ];
      final deviceClaims = claims ?? DeviceClaims();
      final claim = deviceClaims.heldByOther(deviceId);
      if (claim != null && observe) {
        warnings.add('another glint session is driving $deviceId (${claim.describe}); observe:true only reads, '
            'so it takes no claim and does not interfere');
      } else if (claim != null) {
        if (deviceArg == null && !claim.idle) return _claimed(deviceId, claim);
        warnings.add('another glint session is driving $deviceId (${claim.describe}); '
            '${claim.idle ? 'it is idle, so this session drives it' : 'your input and its input will interleave'}');
      }
      final DeviceTarget device;
      IosToolchain? toolchain;
      var iosTransport = iosInput;
      AndroidServer? androidServer;
      XcTestRunner? runner;
      switch (platform) {
        case DevicePlatform.android:
          // Probe the viewport for the real DPR — raw x,y gestures pass logical
          // points and adb takes physical pixels, so without the scale a
          // coordinate tap silently lands in the wrong place (glintId gestures
          // are unaffected: the resolver already yields physical px).
          final baseMs = session.config.attachProbeTimeoutMs;
          final timeoutMs = launchedDeviceId != null && baseMs < 30000 ? 30000 : baseMs;
          final probed = await _probeViewportWithRetry(probe, timeoutMs, onProgress);
          final vp = probed.viewport;
          if (vp == null) {
            warnings.add(
              'could not probe the Android viewport — raw x,y gestures may be '
              'mis-scaled; glintId gestures are unaffected'
              '${probed.lastError != null ? " (last probe error: ${probed.lastError})" : ""}',
            );
          }
          androidServer = observe ? null : await _androidServer(deviceId, adbPath, androidInput, warnings);
          device = AndroidDevice(
            serial: deviceId,
            adbPath: adbPath,
            devicePixelRatio: vp?.dpr ?? 1.0,
            server: androidServer,
            route: requestedRoute ?? InputRoute.auto,
          );
        case DevicePlatform.ios when info?.physical ?? isPhysicalIosUdid(deviceId):
          final probed = await _probeViewportWithRetry(probe, session.config.attachProbeTimeoutMs, onProgress);
          final vp = probed.viewport;
          if (vp == null) {
            return probeFailureResponse(
              lifecycle: await _safeProbeLifecycle(probe),
              lastError: probed.lastError,
              timeoutMs: session.config.attachProbeTimeoutMs,
            );
          }
          if (iosInput == 'indigo') {
            return StructuredResponse.error(
              summary: 'iosInput:indigo is a simulator transport',
              errorKind: GlintErrorKind.invalidArgument,
              nextSteps: const ['on a physical iPhone pick where gestures go with input: auto | app | device'],
            );
          }
          unawaited(warmUpOcr());
          final route = requestedRoute ?? (iosInput == 'dtuhid' ? InputRoute.device : InputRoute.auto);
          device = IosDevice(
              udid: deviceId, logicalWidth: vp.w, logicalHeight: vp.h, devicePixelRatio: vp.dpr, route: route);
          if (route != InputRoute.app) {
            final missing = await _deviceHidMissing(onProgress);
            if (missing != null) {
              warnings.add('device input (system surfaces, the keyboard, buttons) is unavailable: $missing; '
                  'input inside the Flutter app still works');
            }
          }
        case DevicePlatform.ios:
          toolchain =
              await checkIosToolchain(args['iosBridgePath'] as String?, onPhase: (phase) => onProgress?.call(0, phase));
          warnings.addAll(toolchain.warnings);
          iosTransport = await _iosTransport(toolchain, deviceId, iosInput, warnings);
          if (iosBackend == 'xctest') {
            final started =
                await startXcTestRunner(deviceId, toolchain, onPhase: (phase) => onProgress?.call(0, phase));
            if (started.error != null) return started.error!;
            runner = started.runner;
            warnings.addAll(runner!.buildWarnings);
          }
          // A freshly launched app's inspector lags the VM URI by a few seconds;
          // an already-running app probes on the first try so the ceiling is free.
          final baseMs = session.config.attachProbeTimeoutMs;
          final timeoutMs = launchedDeviceId != null && baseMs < 30000 ? 30000 : baseMs;
          final probed = await _probeViewportWithRetry(probe, timeoutMs, onProgress);
          final vp = probed.viewport;
          if (vp == null) {
            return probeFailureResponse(
              lifecycle: await _safeProbeLifecycle(probe),
              lastError: probed.lastError,
              timeoutMs: timeoutMs,
            );
          }
          if (runner == null && session.config.iosNativeRunner) {
            nativeStart = beginNativeRunnerStart(deviceId, toolchain)..listener = (phase) => onProgress?.call(0, phase);
          }
          device = IosSimulator(
            udid: deviceId,
            logicalWidth: vp.w,
            logicalHeight: vp.h,
            devicePixelRatio: vp.dpr,
            bridgePath: toolchain.bridge.path,
            toolchain: toolchain,
            hidMode: iosTransport,
            runner: runner,
            route: requestedRoute ?? InputRoute.auto,
          );
      }

      final setup = device is IosDevice
          ? await readIosDeviceSetup(info?.osVersion)
          : platform == DevicePlatform.ios
              ? await readIosSetup(deviceId, toolchain?.xcode.major,
                  transport: runner != null ? 'xctest' : iosTransport)
              : await readAndroidSetup(deviceId, adbPath, transport: androidServer != null ? 'server' : 'adb');
      final input = describeSetup(setup);
      warnings.addAll(input.warnings);

      // ── 7. Hand the resolved target to the session ────────────────────────
      final rebuilt = rebuild?.deviceId == deviceId;
      await session.attach(vmUri: vmUri, device: device, rebuild: rebuilt, observe: observe);
      if (nativeStart != null) {
        if (await _followNativeRunner(session.active!, nativeStart) case final note?) warnings.add(note);
      } else if (device is IosSimulator && device.runner == null) {
        session.active!.dropNativeRunner();
      }
      if (session.takeLogNote(device.id) case final note?) warnings.add(note);
      unawaited(session.backend.warm());

      // ── 8. Gather post-attach context ─────────────────────────────────────
      final caps = session.backend.capabilities;
      final ui = await session.uiState();
      var lifecycle = await session.lifecycleState();
      final simStatus = platform == DevicePlatform.ios && !isPhysicalIosUdid(deviceId)
          ? await const SimControl().status(deviceId)
          : null;
      var covered = lifecycle != null && lifecycle != 'resumed';
      NativeSurface? surface;
      if (covered) {
        surface = await _readCover(session.active!, nativeStart);
        lifecycle = await session.lifecycleState() ?? lifecycle;
        covered = lifecycle != 'resumed';
        if (covered) {
          warnings.add(_coveredWarning(lifecycle, surface, skipped: awaitSettle || returnScene));
        } else {
          surface = null;
        }
      }
      final deviceName = simStatus?.name ?? info?.name;
      final osVersion = simStatus?.osVersion ?? info?.osVersion;
      // Project dir behind our VM (port→DDS-cwd correlation) — the anchor for
      // app identity and relaunch. Resolved before identity so bundle id/name
      // come from OUR built app, not a different app that also ran here.
      final projectDir = await discovery.projectDirForVm(vmUri);

      // App identity: package from the VM, plus display name / bundle id. Prefer
      // the project-correlated built app; fall back to a device scan only when
      // the project is unknown. Needed for kill_app's terminate.
      final package = _packageName(probe.rootLibraryUri);
      final iosInfo = platform == DevicePlatform.ios && (link?.bundleId == null || link?.displayName == null)
          ? (projectDir != null ? await discovery.appInfoForProject(projectDir) : null) ??
              await discovery.appInfoForDevice(deviceId)
          : null;
      final androidPackage = platform == DevicePlatform.android && vm.pid != null
          ? await discovery.androidPackageForPid(deviceId, vm.pid!)
          : null;
      final bundleId = link?.bundleId ?? iosInfo?.$1 ?? androidPackage;
      final displayName = link?.displayName ?? iosInfo?.$2;
      final appLabel = displayName ?? package ?? link?.appName;
      if (observe) {
        deviceClaims.release(deviceId);
      } else {
        deviceClaims.claim(deviceId, app: appLabel);
      }
      final app = <String, Object?>{
        if (package != null) 'package': package,
        if (displayName != null) 'name': displayName,
        if (bundleId != null) 'bundleId': bundleId,
        if (projectDir != null) 'project': projectDir,
      };
      if (session.backend case final XcTestBackend b) b.bundleId = bundleId;
      session.active!
        ..package = package
        ..displayName = displayName
        ..bundleId = bundleId
        ..deviceName = deviceName
        ..osVersion = osVersion ?? (platform == DevicePlatform.android ? setup.runtime : null)
        ..inputSetup = input.line.replaceFirst('setup: ', '')
        ..projectDir = projectDir
        ..observeOnly = observe;
      session.markOwnedApp([package, bundleId]);
      session.watches.identified(session.active!);

      // Remember this attach so a future cold start can relaunch it.
      final appKey = package ?? _basename(projectDir) ?? link?.appName;
      if (appKey != null) {
        final now = DateTime.now();
        session.attachHistory.record(AttachRecord(
          appKey: appKey,
          displayName: displayName ?? package,
          bundleId: bundleId,
          deviceId: deviceId,
          platform: platform.name,
          deviceName: deviceName,
          osVersion: osVersion,
          projectDir: projectDir,
          firstSeen: now,
          lastSeen: now,
        ));
      }

      Map<String, Object?>? settleData;
      if (awaitSettle && !covered) {
        final r = await session.settleDetector.awaitSettle(
          ceilingMs: session.config.settleCeilingMs,
          quietFramesNeeded: session.config.settleQuietFrames,
        );
        settleData = {'settled': r is SettledOk, 'elapsedMs': r.elapsedMs};
      }

      String? sceneText;
      if (returnScene && !covered) sceneText = await _renderScene(session);

      // ── 9. Build the reply ────────────────────────────────────────────────
      final dartVersion = vm.version;
      final screen = <String, Object?>{
        if (device is IosSimulator) ...{
          'logicalWidth': device.logicalWidth,
          'logicalHeight': device.logicalHeight,
          'devicePixelRatio': device.devicePixelRatio,
        },
        if (ui.orientation != null) 'orientation': ui.orientation,
        if (simStatus?.appearance != null)
          'appearance': simStatus!.appearance
        else if (ui.brightness != null)
          'appearance': ui.brightness,
        if (simStatus?.contentSize != null) 'textSize': simStatus!.contentSize,
        if (ui.locale != null) 'locale': ui.locale,
        if (ui.keyboardBottomPx > 0) 'keyboardVisible': true,
      };

      final others = session.apps.where((a) => a.id != deviceId).toList();
      return StructuredResponse(
        summary:
            '${rebuilt ? '${_reattached(rebuild!, device)}; ' : ''}attached to ${deviceName ?? platform.name} ($deviceId)'
            '${appLabel != null ? " running $appLabel" : ""}'
            '${projectDir != null ? " from ${_tildePath(projectDir)}" : ""} '
            'at $vmUri'
            '${others.isNotEmpty ? " · ${others.length} other app(s) still attached" : ""}'
            '${surface.replyLine}'
            '${frontedAppId != null ? "\n$frontedAppId was already running: brought it to the front and attached to it" : ""}'
            '${openedAppId != null ? "\nopened installed $openedAppId without a rebuild: this is the installed build, not the current source" : ""}'
            '\ninput: ${device.route.name} · ${input.line}'
            '${device.abilities.line == null ? '' : '\nnot on this device: ${device.abilities.line}'}',
        warnings: warnings,
        nextSteps: [
          if (surface?.answerStep case final answer?)
            answer
          else if (covered)
            'call `get_scene` to read what is over the app, then tap its buttons by text',
          if (!returnScene && !covered) 'call `get_scene` to read the current screen',
          if (observe)
            'observing only: tap, type, scroll and hot_reload are refused; attach again without observe to drive the app'
          else
            'use `tap` / `swipe` / `type` / `hardware_button` to drive the app',
          if (others.isNotEmpty)
            'switch with attach app:"<name>", or target once with app:"<name>" '
                'on any tool: ${others.map((a) => '"${a.label}"').join(", ")}',
          'call glint-network__network_attach vmServiceUri:"$vmUri" for HTTP '
              'monitoring — same URI, separate connection, no conflict',
        ],
        data: {
          'platform': platform.name,
          'device': deviceId,
          if (deviceName != null) 'deviceName': deviceName,
          if (osVersion != null) 'osVersion': osVersion,
          if (simStatus?.deviceType != null) 'deviceType': simStatus!.deviceType,
          if (simStatus?.state != null) 'state': simStatus!.state,
          if (app.isNotEmpty) 'app': app,
          'vmUri': vmUri.toString(),
          'mode': 'flutter',
          if (observe) 'observe': true,
          if (frontedAppId != null) 'broughtToFront': true,
          if (dartVersion != null && dartVersion.isNotEmpty) 'dartVersion': dartVersion.split(' ').first,
          if (lifecycle != null) 'appState': lifecycle,
          if (surface != null) 'surface': surface.toJson(),
          'hardwareButtons': [for (final b in caps.hardwareButtons) b.name],
          if (device.abilities.gaps.isNotEmpty) 'abilities': {'missing': device.abilities.toJson()},
          'autoDetected': {
            'vmUri': vmUriArg == null,
            'platform': platformArg == null,
            'device': deviceArg == null,
            'correlated': link != null,
          },
          'screen': screen,
          if (toolchain != null) 'toolchain': toolchain.toJson(),
          'setup': input.json,
          'inputRoute': device.route.name,
          if (device is IosSimulator) 'nativeRunner': _nativeRunnerState(session.active!, session.config),
          if (settleData != null) 'settle': settleData,
          if (sceneText != null) 'scene': sceneText,
          'apps': session.appsJson(),
        },
      );
    } finally {
      nativeStart?.listener = null;
      await probe.disconnect();
    }
  }

  /// Says the automatic errors watcher is on, how to be woken by it, and which earlier watches resumed.
  StructuredResponse _announceWatcher(GlintSession session, StructuredResponse response, {required bool observe}) {
    final app = session.active;
    if (app == null) return response;
    final registry = session.watches;
    if (app.deviceMode) {
      return observe
          ? response.addWarnings(['device mode has no Flutter VM, so no error watch is armed; screenshots still work'])
          : response;
    }
    final resumed = registry.takeResumed();
    final resumedLine = resumed.isEmpty ? '' : '\nresumed watches: ${resumed.join(', ')}';
    if (!registry.autoCovers(app)) {
      return response.copyWith(summary: '${response.summary}\nerror watcher off for this app (cancelled)$resumedLine');
    }
    final path = registry.events.path;
    final monitor = 'tail -n0 -F $path';
    return response.copyWith(
      summary: '${response.summary}\nerror watcher on (watch "${WatchRegistry.autoId}")$resumedLine',
      nextSteps: [
        ...response.nextSteps,
        'Before going idle, start `$monitor` in a monitor that wakes you per line (a plain background shell won\'t). One per session.',
      ],
      data: {
        ...?response.data,
        'errorsWatch': {'watch': WatchRegistry.autoId, 'eventsFile': path, 'monitor': monitor},
        if (resumed.isNotEmpty) 'resumedWatches': resumed,
      },
    );
  }

  /// observe:true only reads what already runs, so anything that would start an app or a device is refused.
  StructuredResponse _observeNeedsRunningApp(String what) => StructuredResponse.error(
        summary: 'observe:true cannot $what: it only reads an app that is already running',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const [
          'start the app yourself, then attach observe:true',
          'or attach without observe to let glint launch it',
        ],
      );

  /// Hands the background runner start to [app] and waits a moment for it, so a warm start serves the first read; the warning to show when it is not ready, else null.
  Future<String?> _followNativeRunner(AppSession app, NativeRunnerStart start,
      {Future<double?> Function(XcTestRunner runner)? pixelsPerPoint}) async {
    app.nativeRunnerNote = 'the XCTest runner is starting (${start.phase})';
    Future<String?> adopt() async {
      final r = await start.result;
      final runner = r.runner;
      final scale = runner == null ? null : await pixelsPerPoint?.call(runner);
      if (runner != null && (pixelsPerPoint == null || scale != null)) {
        app.adoptNativeRunner(runner, pixelsPerPoint: scale);
        return null;
      }
      final why = r.error;
      final problem = why == null
          ? 'the XCTest runner did not report the screen size, so device-mode pixels cannot be mapped to it'
          : '${why.summary}${why.data?['detail'] == null ? '' : ' (${why.data!['detail']})'}';
      app.nativeRunnerNote = 'native reads stay on the bridge reader: $problem';
      return '${app.nativeRunnerNote}; system alerts over the app may go unseen. '
          'Detach and attach again to retry, or turn the runner off with config op:set key:iosNativeRunner value:false';
    }

    final adopting = adopt();
    final waited = await adopting.timeout(nativeRunnerGrace, onTimeout: () => nativeRunnerPending);
    start.listener = null;
    if (!identical(waited, nativeRunnerPending)) return waited;
    return 'the XCTest runner is still starting (${start.phase}). '
        'Until it is up, system alerts over the app may go unseen; get_scene warns while it is starting';
  }

  String _nativeRunnerState(AppSession app, GlintConfig config) {
    if (app.nativeReader is RunnerNativeReader) return 'ready';
    if (!config.iosNativeRunner) return 'off';
    return app.nativeRunnerNote?.startsWith('native reads stay') ?? false ? 'unavailable' : 'starting';
  }

  /// After a failed attach, stops and renders the recordings of apps that are gone.
  Future<StructuredResponse> _endDeadRecordings(GlintSession session, StructuredResponse response) async {
    final dead = [
      for (final app in session.apps)
        if (!app.isLive && session.runs.isRecording(app.id)) app.id,
    ];
    if (dead.isEmpty) return response;
    final clips = [for (final id in dead) ...await session.runs.interrupt(id)];
    await session.runs.waitFor(clips);
    return response.mergeData({
      'clips': [for (final c in clips) c.toJson()],
    }).addWarnings([
      'recording stopped because the app is gone; the next attach starts it again${clips.map((c) => '\n${c.line}').join()}',
    ]);
  }

  /// Turns flow recording on or off for the attached device; a failure is a warning, never a failed attach.
  Future<StructuredResponse> _recording(GlintSession session, bool? arg, StructuredResponse response) async {
    final id = response.data?['device'];
    final app = id is String ? session.appFor(id) : null;
    if (app == null) return response;
    final runs = session.runs;
    if (arg == false) {
      runs.declined.add(app.id);
      runs.forget(app.id);
    }
    if (arg == true) runs.declined.remove(app.id);
    if (arg == false || (app.observeOnly && runs.isRecording(app.id))) {
      final clips = await runs.finish(app.id);
      await runs.waitFor(clips);
      if (arg != true) {
        return response.mergeData({
          'recording': {'on': false},
          if (clips.isNotEmpty) 'clips': [for (final c in clips) c.toJson()],
        }).copyWith(summary: '${response.summary}\nrecording: off${clips.map((c) => '\n${c.line}').join()}');
      }
    }
    final wanted = arg ??
        (runs.isRecording(app.id) ||
            runs.interrupted.contains(app.id) ||
            (runs.onByDefault && !runs.declined.contains(app.id)));
    if (!wanted) return response;
    final status = await runs.start(app, name: session.sessions.active?.name);
    final shown = response.mergeData({'recording': status.toJson()});
    if (!status.on) {
      return shown.addWarnings([
        'not recording (${status.errorKind}): ${status.reason}${status.instead == null ? '' : '; ${status.instead}'}',
      ]).copyWith(nextSteps: [...shown.nextSteps, if (status.instead != null) status.instead!]);
    }
    return shown.copyWith(
      summary: '${response.summary}\nrecording: on, one video per flow in ${_tildePath(status.dir!)}. '
          'The video shows whatever is on screen, typed text included',
      warnings: [...shown.warnings, if (status.warning != null) status.warning!],
      nextSteps: [
        ...shown.nextSteps,
        'name each flow before driving it: session op:open name:"sign in"; session op:close or detach renders its clip',
      ],
    );
  }

  /// Applies `showTouches` (the argument, else the session setting) and reports how the attached app took it; a failure is a warning, never a failed attach.
  Future<StructuredResponse> _showTouches(GlintSession session, bool? arg, StructuredResponse response) async {
    final app = session.active;
    if (app == null || (arg == null && !session.config.showTouches)) return response;
    if (arg != null) session.config.showTouches = arg;
    final want = session.config.showTouches;
    if (app.deviceMode && !want) return response;
    final all = arg == null ? const <AppSession, TouchesOutcome>{} : await session.applyShowTouches();
    final outcome = all[app] ?? await app.setShowTouches(want);
    final shown = response.mergeData({'touches': outcome.toJson()});
    if (!outcome.failed) {
      return outcome.on ? shown.copyWith(summary: '${response.summary}\ntouches: ${outcome.describe}') : shown;
    }
    return shown.addWarnings([
      'touches are not shown (${outcome.errorKind!.name}): ${outcome.detail}'
          '${outcome.nextSteps.isEmpty ? '' : '; ${outcome.nextSteps.first}'}',
    ]);
  }

  /// Refuses to auto-pick [deviceId] while another live glint session drives it.
  StructuredResponse _claimed(String deviceId, DeviceClaim claim) => StructuredResponse.error(
        summary: '$deviceId is being driven by another glint session',
        errorKind: GlintErrorKind.deviceClaimed,
        detail: '${claim.describe}; attaching would mix your input with its input',
        nextSteps: [
          'attach to your own device: attach device:"<udid or serial>" (attach dryRun:true lists them)',
          'only if you mean to share it: attach device:"$deviceId"',
        ],
      );

  /// Starts glint's resident server on [serial] unless [mode] is `adb`; on failure input stays on `adb shell input`, with a warning.
  Future<AndroidServer?> _androidServer(String serial, String adbPath, String mode, List<String> warnings) async {
    if (mode == 'adb') return null;
    var dex = locateAndroidServerDex();
    if (dex == null && Platform.environment[noBridgeDownloadEnv] != 'true') {
      final dest = cachedAndroidServerPath();
      try {
        await downloadReleaseAsset(androidServerAssetName, dest);
        dex = dest;
      } on Object catch (e) {
        try {
          dex = await buildAndroidServerDex(dest, adbPath: adbPath);
        } on AndroidServerError catch (built) {
          warnings.add(
              'the glint Android server could not be downloaded ($e) or built from source (${built.message}); input uses adb shell input');
          return null;
        }
      }
    }
    if (dex == null) {
      if (mode == 'server') {
        warnings.add('no glint Android server build found; input uses adb shell input. '
            'Build it with native/android_server/build.sh or set $androidServerEnv');
      }
      return null;
    }
    final server = AndroidServer(serial: serial, adbPath: adbPath, dexPath: dex);
    try {
      await server.start();
      return server;
    } on AndroidServerError catch (e) {
      if (e.message.contains('already registered')) {
        final others = await otherDeviceServers(serial, adbPath);
        warnings.add('the glint Android server could not start: another automation tool holds the '
            'accessibility connection${others.isEmpty ? '' : ' (${others.join(', ')})'}; input uses adb shell input. '
            'Stop that tool and attach again to use the server');
      } else {
        warnings.add('the glint Android server did not start (${e.message}); input uses adb shell input');
      }
      return null;
    }
  }

  /// Asks the bridge which input transport it opens for [udid], so later commands pin it; warns when it fell back or failed.
  Future<String> _iosTransport(IosToolchain toolchain, String udid, String mode, List<String> warnings) async {
    if (toolchain.blocker != null) return mode == 'auto' ? 'indigo' : mode;
    final t = await readIosTransport(toolchain.bridge.path, udid, mode);
    if (t.fallback != null) {
      warnings.add('dtuhid is unavailable (${t.fallback}), so taps and keys '
          'go through indigo, which the simulator drops once dtuhidd is active; '
          'if taps do nothing, reboot the simulator');
    }
    if (t.transport == null) {
      warnings.add('the bridge could not open iosInput:$mode (${t.error}); '
          'gestures will fail until it can, attach again with iosInput:auto');
    }
    return t.transport ?? mode;
  }

  StructuredResponse _adbMissing() => StructuredResponse.error(
        summary: 'adb not found — cannot drive an Android emulator',
        errorKind: GlintErrorKind.invalidArgument,
        detail: 'looked on PATH, \$ANDROID_HOME, \$ANDROID_SDK_ROOT, '
            '~/Library/Android/sdk and ~/Android/Sdk',
        nextSteps: const [
          'pass adbPath:"<sdk>/platform-tools/adb"',
          'or set ANDROID_HOME so glint can find it',
        ],
      );

  /// Reply for an instant switch to an already-attached app.
  Future<StructuredResponse> _switched(GlintSession session, AppSession app, {required bool returnScene}) async {
    String? sceneText;
    if (!app.deviceMode) await app.refreshSceneMode().timeout(AppSession.surfaceReadTimeout, onTimeout: () {});
    final covered = !app.deviceMode && app.sceneMode == SceneMode.native;
    final surface = covered ? await app.readNativeSurface() : null;
    if (returnScene && !app.deviceMode && !covered) {
      try {
        sceneText = await _renderScene(session);
      } on Object {
        sceneText = null;
      }
    }
    return StructuredResponse(
      summary: 'switched to ${app.label} on ${app.deviceName ?? app.id}'
          '${app.deviceMode ? " (device mode)" : ""}'
          '${surface.replyLine}',
      nextSteps: [
        if (surface?.answerStep case final answer?)
          answer
        else if (covered)
          'call `get_scene` to read what is over the app, then tap its buttons by text',
        if (!returnScene && !app.deviceMode && !covered) 'call `get_scene` to read the current screen',
        if (app.deviceMode && (session.nativeReader is RunnerNativeReader || session.nativeReader is OcrNativeReader))
          'call `get_scene` to read the screen and any prompt; tap its items by text or glintId',
        if (app.deviceMode) 'call `device op:screenshot` to see the screen',
      ],
      data: {
        'switched': true,
        'platform': app.platform.name,
        'device': app.id,
        if (app.deviceName != null) 'deviceName': app.deviceName,
        if (!app.deviceMode)
          'app': {
            if (app.package != null) 'package': app.package,
            if (app.displayName != null) 'name': app.displayName,
            if (app.bundleId != null) 'bundleId': app.bundleId,
          },
        if (app.vmUri != null) 'vmUri': app.vmUri.toString(),
        'mode': app.deviceMode ? 'device' : 'flutter',
        if (surface != null) 'surface': surface.toJson(),
        if (sceneText != null) 'scene': sceneText,
        'apps': session.appsJson(),
      },
    );
  }

  /// The pause event kind when the Flutter isolate is stopped (breakpoint, exception, interrupt); null when it runs or cannot be asked.
  Future<String?> _pausedIsolate(VmServiceRuntime probe) async {
    try {
      final isolate = await probe.rawService.getIsolate(probe.flutterIsolateId).timeout(const Duration(seconds: 2));
      final kind = isolate.pauseEvent?.kind;
      return AppSession.pauseKinds.contains(kind) ? kind : null;
    } on Object {
      return null;
    }
  }

  StructuredResponse _stoppedApp(Uri vmUri, int pid, String state, AppDeviceLink? link, String command) {
    final deviceId =
        link?.deviceId ?? RegExp(r'CoreSimulator/Devices/([0-9A-Fa-f-]{36})').firstMatch(command)?.group(1);
    return StructuredResponse.error(
      summary: 'the app at $vmUri is stopped (process $pid, state $state), so it cannot answer',
      errorKind: GlintErrorKind.appUnresponsive,
      detail: 'ps shows pid $pid in state $state while the simulator is unlocked: a debugger or a stop signal froze '
          'the process, so the VM behind $vmUri gets no turns',
      nextSteps: [
        'resume it: continue in the debugger, or `kill -CONT $pid`, then attach again',
        if (link?.bundleId case final bundleId? when deviceId != null)
          'or relaunch it: attach device:"$deviceId" launch:"$bundleId"'
        else
          'or relaunch it with attach launch:"<project path>"',
      ],
    ).mergeData({'cause': 'processStopped', 'pid': pid, 'processState': state});
  }

  StructuredResponse _stoppedOwner(Uri vmUri, int pid, String state, String command) {
    final tool = command.contains('flutter') || command.contains('development-service');
    return StructuredResponse.error(
      summary: 'the ${tool ? '`flutter run` process' : 'process serving the VM service'} (pid $pid, state $state) is '
          'stopped, so the app at $vmUri cannot answer',
      errorKind: GlintErrorKind.appUnresponsive,
      detail:
          'ps shows pid $pid in state $state: it is connected to the VM service at $vmUri and was suspended (Ctrl+Z '
          'in its terminal) or stopped by a signal, so nothing reaches the app through it',
      nextSteps: [
        'resume it: `fg` in the terminal where it was suspended, or `kill -CONT $pid`, then attach again',
        'or start the app again with attach launch:"<project path>"',
      ],
    ).mergeData(
        {'cause': 'processStopped', 'pid': pid, 'processState': state, 'process': tool ? 'flutterRun' : 'vmOwner'});
  }

  /// The most the diagnosis lookups after a failed attach may take together.
  static const _diagnosisLimit = Duration(seconds: 5);

  /// The VM took the connection but the app never answered: most often a locked simulator keeping it suspended.
  Future<StructuredResponse> _unresponsiveApp(
      DiscoveryResult scan, Uri vmUri, RuntimeUnresponsiveError e, String adbPath) async {
    final ios = scan.devicesFor(DevicePlatform.ios);
    final android = scan.devicesFor(DevicePlatform.android);
    final discovery = DeviceDiscovery(adbPath: adbPath);
    final (lockedOrNull, front, simulatorApp, vm) = await (
      Future.wait([
        for (final d in ios)
          if (!d.physical) const SimControl().isLocked(d.id).then((l) => l == true ? d : null)
      ]),
      android.length == 1 ? discovery.foregroundPackage(android.single.id) : Future<String?>.value(null),
      ios.isEmpty
          ? Future<AppDeviceLink?>.value(null)
          : discovery.correlate(vmUri, DevicePlatform.ios).then<AppDeviceLink?>((v) => v, onError: (Object _) => null),
      ios.isEmpty ? Future<VmProcesses?>.value(null) : vmProcesses(vmUri.port).then<VmProcesses?>((v) => v),
    ).wait.timeout(
          _diagnosisLimit,
          onTimeout: () => (const <BootedDevice?>[], null, null, null),
        );
    final locked = [
      for (final d in lockedOrNull)
        if (d != null) d
    ];
    if (locked.isEmpty && front == null && vm != null) {
      final app = vm.app;
      if (app != null && vm.appCheck?.life == ProcessLife.stopped) {
        return _stoppedApp(vmUri, app, vm.appCheck!.state ?? 'T', simulatorApp, vm.appCommand ?? '');
      }
      final owner = vm.owner;
      if (owner != null && owner != app && vm.ownerCheck?.life == ProcessLife.stopped) {
        return _stoppedOwner(vmUri, owner, vm.ownerCheck!.state ?? 'T', vm.ownerCommand ?? '');
      }
      if (vm.stoppedPeer case final peer?) {
        return _stoppedOwner(vmUri, peer, vm.stoppedPeerState ?? 'T', vm.stoppedPeerCommand ?? '');
      }
    }
    return StructuredResponse.error(
      summary: locked.isNotEmpty
          ? '${locked.map((d) => d.name).join(", ")} is locked, so the app is suspended and cannot be attached'
          : front != null
              ? 'the app at $vmUri is not answering; $front is in the foreground, so the app is probably in the background or closed'
              : 'the app at $vmUri is not answering: it is suspended, paused in a debugger, or frozen',
      errorKind: GlintErrorKind.appUnresponsive,
      detail: e.toString(),
      nextSteps: [
        if (locked.isNotEmpty) ...[
          'attach mode:"device" device:"${locked.first.id}", then hardware_button unlock',
          'then attach again',
        ] else if (front != null) ...[
          'bring the app back to the foreground (reopen it from the launcher), then attach again',
          'if back closed it on its first screen, relaunch it with attach device:"${android.single.id}"',
        ] else ...[
          if (simulatorApp?.bundleId case final bundleId?)
            'if it is in the background, bring it to the front: attach device:"${simulatorApp!.deviceId}" launch:"$bundleId"',
          'attach mode:"device", then device op:screenshot to see what is in front',
          'if a debugger paused the app, resume it, then attach again',
        ],
      ],
    );
  }

  /// Choose one running app from [running] by [appArg] / [deviceArg]; with
  /// neither, only an unambiguous single app is picked.
  ({RunningApp? app, String? reason}) _pickRunning(
    List<RunningApp> running, {
    String? appArg,
    String? deviceArg,
  }) {
    if (appArg != null) {
      final hits = running.where((r) => r.matches(appArg)).toList();
      if (hits.length == 1) return (app: hits.single, reason: null);
      return (
        app: null,
        reason: hits.isEmpty
            ? 'no running app matches app:"$appArg"'
            : 'app:"$appArg" matches ${hits.length} running apps — pick one',
      );
    }
    if (deviceArg != null) {
      final hits = running.where((r) => r.deviceId == deviceArg).toList();
      if (hits.length == 1) return (app: hits.single, reason: null);
      if (hits.isEmpty && running.length == 1) {
        return (app: running.single, reason: null);
      }
      return (
        app: null,
        reason: hits.isEmpty
            ? 'no running app could be correlated to device $deviceArg'
            : '${hits.length} running apps on $deviceArg — pick one by app',
      );
    }
    if (running.length == 1) return (app: running.single, reason: null);
    return (
      app: null,
      reason: 'multiple running Flutter apps found — re-call attach with app '
          'or device',
    );
  }

  /// Bind a device with no Flutter app — perception via screenshots, interaction via x,y (iOS sized to screenshot pixels, dpr=1).
  Future<StructuredResponse> _attachDeviceMode(
    GlintSession session,
    DiscoveryResult scan,
    Map<String, Object?> args,
    String? platformArg,
    String adbPath,
    void Function(int, String?)? onProgress,
  ) async {
    if (args['input'] == 'app') {
      return StructuredResponse.error(
        summary: 'input:app needs a Flutter app, and device mode has none',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const [
          'attach to a running Flutter app for input:app, or drop input to drive the device with real touches'
        ],
      );
    }
    // Resolve the target device.
    final deviceArg = args['device'] as String?;
    BootedDevice? target;
    if (deviceArg != null) {
      for (final d in scan.devices) {
        if (d.id == deviceArg) {
          target = d;
          break;
        }
      }
      if (target == null && isPhysicalIosUdid(deviceArg)) {
        target = scan.phones.where((p) => p.udid == deviceArg).firstOrNull?.toDevice() ??
            BootedDevice(platform: DevicePlatform.ios, id: deviceArg, name: 'iPhone', physical: true);
      }
      if (target == null) {
        final p = _platformFromArg(platformArg);
        if (p == null) {
          return StructuredResponse.error(
            summary: 'device $deviceArg is not booted and platform is unknown',
            errorKind: GlintErrorKind.invalidArgument,
            nextSteps: const [
              'boot the device, or pass platform: ios | android',
            ],
          );
        }
        // Not booted — bring it up so we can drive it ("open the simulator").
        if (p == DevicePlatform.ios) {
          onProgress?.call(0, 'booting $deviceArg');
          final bootErr = await const AppLauncher().ensureBooted(p, deviceArg);
          if (bootErr != null) {
            return StructuredResponse.error(
              summary: 'could not boot device $deviceArg',
              errorKind: GlintErrorKind.backendToolError,
              detail: bootErr,
            );
          }
        }
        target = BootedDevice(platform: p, id: deviceArg, name: deviceArg);
      }
    } else {
      final platform = _platformFromArg(platformArg);
      final candidates = platform != null ? scan.devicesFor(platform) : scan.devices;
      if (candidates.isEmpty && platform != DevicePlatform.android && scan.choices.any((d) => d.idle)) {
        return _selection(
            'no booted device; a paired iPhone is idle, so re-call attach with its device to wake it', scan);
      }
      if (candidates.isEmpty) {
        return StructuredResponse.error(
          summary: 'no booted device to attach to',
          errorKind: GlintErrorKind.targetNotFound,
          nextSteps: const ['boot a simulator/emulator, then call attach'],
        );
      }
      if (candidates.length > 1) {
        return _selection(
          'multiple booted devices — re-call attach with one device',
          scan,
        );
      }
      target = candidates.single;
    }

    String? transport;
    if (target.platform == DevicePlatform.ios && target.physical) {
      final woken = await _wakePhone(target.id, onProgress);
      if (woken.error != null) return woken.error!;
      transport = woken.transport;
    }

    // Size the device from a screenshot — also the coordinate reference.
    final shotPath = '${Directory.systemTemp.path}/glint-attach-${target.id}.png';
    final shot = await _probeScreenSize(target, adbPath, shotPath);
    final screen = (shot.width != null && shot.height != null)
        ? {'width': shot.width, 'height': shot.height, 'unit': 'screenshot-pixels'}
        : null;

    final warnings = <String>[];
    final deviceClaims = claims ?? DeviceClaims();
    final observe = argBool(args, 'observe') ?? false;
    final claim = deviceClaims.heldByOther(target.id);
    if (claim != null && observe) {
      warnings.add('another glint session is driving ${target.id} (${claim.describe}); observe:true only reads, '
          'so it takes no claim and does not interfere');
    } else if (claim != null) {
      if (args['device'] == null && !claim.idle) return _claimed(target.id, claim);
      warnings.add('another glint session is driving ${target.id} (${claim.describe}); '
          '${claim.idle ? 'it is idle, so this session drives it' : 'your input and its input will interleave'}');
    }
    final DeviceTarget device;
    IosToolchain? toolchain;
    NativeRunnerStart? nativeStart;
    switch (target.platform) {
      case DevicePlatform.ios when target.physical:
        if (screen == null) {
          return StructuredResponse.error(
            summary: 'could not capture the screen to size iPhone ${target.id}',
            errorKind: GlintErrorKind.backendToolError,
            detail: shot.error,
            nextSteps: const [
              'unlock the iPhone and check `xcrun devicectl list devices` shows it connected, then retry'
            ],
          );
        }
        final missing = await _deviceHidMissing(onProgress);
        if (transport == 'localNetwork') {
          warnings.add(
              'the iPhone is on Wi-Fi only: screenshots and `device op:status` work, but touches, keys and buttons need the cable');
        }
        if (missing != null) {
          return StructuredResponse.error(
            summary: 'device input for iPhone ${target.id} is unavailable',
            errorKind: GlintErrorKind.unsupportedBackendAction,
            detail: missing,
            nextSteps: DeviceHidFailure.missing.nextSteps,
          );
        }
        unawaited(warmUpOcr());
        device = IosDevice(
          udid: target.id,
          logicalWidth: shot.width!.toDouble(),
          logicalHeight: shot.height!.toDouble(),
          devicePixelRatio: 1.0,
          route: InputRoute.device,
        );
      case DevicePlatform.ios:
        toolchain =
            await checkIosToolchain(args['iosBridgePath'] as String?, onPhase: (phase) => onProgress?.call(0, phase));
        warnings.addAll(toolchain.warnings);
        final iosTransport = await _iosTransport(toolchain, target.id,
            switch (args['iosInput']) { 'dtuhid' => 'dtuhid', 'indigo' => 'indigo', _ => 'auto' }, warnings);
        // iOS taps inject a ratio of the size, so the size is required.
        if (screen == null) {
          return StructuredResponse.error(
            summary: 'could not capture the screen to size device ${target.id}',
            errorKind: GlintErrorKind.backendToolError,
            detail: shot.error,
          );
        }
        XcTestRunner? runner;
        double? pixelsPerPoint;
        if (args['iosBackend'] != 'xctest' && session.config.iosNativeRunner) {
          nativeStart = beginNativeRunnerStart(target.id, toolchain)..listener = (phase) => onProgress?.call(0, phase);
        }
        if (args['iosBackend'] == 'xctest') {
          final started = await startXcTestRunner(target.id, toolchain, onPhase: (phase) => onProgress?.call(0, phase));
          if (started.error != null) return started.error!;
          runner = started.runner;
          warnings.addAll(runner!.buildWarnings);
          final points = await runner.screenPoints();
          if (points == null) {
            return StructuredResponse.error(
              summary: 'the XCTest runner did not report the screen size, so pixel taps cannot be mapped to it',
              errorKind: GlintErrorKind.backendToolError,
              detail: 'GET /status on port ${runner.port} had no screen',
              nextSteps: const [
                'attach again with mode:"device" iosBackend:"xctest" to restart the runner',
                'or attach mode:"device" without iosBackend and tap by x,y from a screenshot',
              ],
            );
          }
          final longestPixels = shot.width! > shot.height! ? shot.width! : shot.height!;
          pixelsPerPoint = longestPixels / (points.w > points.h ? points.w : points.h);
        }
        device = IosSimulator(
          udid: target.id,
          logicalWidth: shot.width!.toDouble(),
          logicalHeight: shot.height!.toDouble(),
          devicePixelRatio: 1.0,
          bridgePath: toolchain.bridge.path,
          toolchain: toolchain,
          hidMode: iosTransport,
          runner: runner,
          pixelsPerPoint: pixelsPerPoint,
        );
      case DevicePlatform.android:
        // Android taps take raw pixels; the size only enables center scroll.
        if (screen == null && shot.error != null) {
          warnings.add('could not size the screen: ${shot.error}');
        }
        device = AndroidDevice(
          serial: target.id,
          adbPath: adbPath,
          screenWidth: shot.width?.toDouble(),
          screenHeight: shot.height?.toDouble(),
          server: observe
              ? null
              : await _androidServer(target.id, adbPath, (args['androidInput'] as String?) ?? 'auto', warnings),
        );
    }

    final bound = await session.attachDevice(device: device);
    bound.observeOnly = observe;
    unawaited(session.backend.warm());
    if (observe) {
      deviceClaims.release(target.id);
    } else {
      deviceClaims.claim(target.id);
    }
    if (nativeStart != null) {
      final screenWidth = shot.width!, screenHeight = shot.height!;
      final note = await _followNativeRunner(bound, nativeStart, pixelsPerPoint: (runner) async {
        final points = await runner.screenPoints();
        if (points == null) return null;
        final longestPixels = screenWidth > screenHeight ? screenWidth : screenHeight;
        return longestPixels / (points.w > points.h ? points.w : points.h);
      });
      if (note != null) warnings.add(note);
    }
    final nativeRead = bound.nativeReader is RunnerNativeReader || bound.nativeReader is OcrNativeReader;

    final caps = session.backend.capabilities;
    final simStatus =
        target.platform == DevicePlatform.ios && !target.physical ? await const SimControl().status(target.id) : null;
    bound.deviceName = simStatus?.name ?? target.name;
    bound.osVersion = simStatus?.osVersion ?? target.osVersion;

    return StructuredResponse(
      summary: 'attached (device mode) to ${simStatus?.name ?? target.name} '
          '(${target.id}) — no Flutter app; drive via screenshot + coordinates'
          '${device.abilities.line == null ? '' : '\nnot on this device: ${device.abilities.line}'}',
      warnings: warnings,
      nextSteps: [
        if (nativeRead)
          'call `get_scene` to read the screen, native apps and permission prompts included; tap its items by text or glintId',
        'call `device op:screenshot` to see the screen',
        if (observe)
          'observing only: tap, swipe and the rest are refused; attach again without observe to drive the device'
        else
          'tap / swipe with x,y in screenshot pixels',
        if (target.platform == DevicePlatform.ios && !target.physical && !nativeRead)
          if (!session.config.iosNativeRunner)
            'config op:set key:iosNativeRunner value:true, then attach again, to read and tap system alerts and native screens by text'
          else
            'get_scene reads native screens and system alerts once the runner is up; until then use device op:screenshot',
      ],
      data: {
        'platform': target.platform.name,
        'device': target.id,
        'nativeRead': nativeRead,
        if (device is IosSimulator) 'nativeRunner': _nativeRunnerState(bound, session.config),
        'deviceName': simStatus?.name ?? target.name,
        if (simStatus?.osVersion != null) 'osVersion': simStatus!.osVersion,
        if (simStatus?.deviceType != null) 'deviceType': simStatus!.deviceType,
        if (simStatus?.state != null) 'state': simStatus!.state,
        if (simStatus?.appearance != null) 'appearance': simStatus!.appearance,
        'mode': 'device',
        if (observe) 'observe': true,
        'hardwareButtons': [for (final b in caps.hardwareButtons) b.name],
        if (device.abilities.gaps.isNotEmpty) 'abilities': {'missing': device.abilities.toJson()},
        if (screen != null) 'screen': screen,
        if (toolchain != null) 'toolchain': toolchain.toJson(),
      },
    );
  }

  static const _firstTunnelIos = 17;

  /// Wakes an idle iPhone; the transport it answered on, or the reply saying why it cannot be driven.
  Future<({String? transport, String? why, StructuredResponse? error})> _wakePhone(
      String udid, void Function(int, String?)? onProgress) async {
    onProgress?.call(0, 'waking the iPhone $udid');
    final woken = await wakePhone(udid);
    final problem = woken.problem;
    return (
      transport: woken.transport,
      why: problem?.detail,
      error: problem == null
          ? null
          : StructuredResponse.error(
              summary: 'the iPhone $udid cannot be driven',
              errorKind: GlintErrorKind.deviceNotConnected,
              detail: problem.detail,
              nextSteps: problem.nextSteps,
            ),
    );
  }

  /// Screenshot just to read the screen size. iOS goes through simctl (the
  /// IosSimulator can't be built before its size is known); Android through the
  /// adb backend.
  Future<ScreenshotResult> _probeScreenSize(BootedDevice target, String adbPath, String path) {
    if (target.platform == DevicePlatform.ios && target.physical) {
      return IosDevice(udid: target.id, logicalWidth: 1, logicalHeight: 1, devicePixelRatio: 1)
          .createBackend()
          .screenshot(path);
    }
    return target.platform == DevicePlatform.ios
        ? const SimControl().screenshot(target.id, path)
        : AndroidDevice(serial: target.id, adbPath: adbPath).createBackend().screenshot(path);
  }

  /// Fetches the Device Hub helper when this install has none; the reason when it cannot, null when it is ready.
  Future<String?> _deviceHidMissing(void Function(int, String?)? onProgress) async {
    if (locateDeviceHid() != null) return null;
    onProgress?.call(0, 'downloading the glint-devicehid helper');
    try {
      await ensureDeviceHid();
      return null;
    } on DeviceHidError catch (e) {
      return e.detail;
    }
  }

  /// The app lifecycle from the probe runtime, or null when the eval fails; used to explain a failed probe.
  Future<String?> _safeProbeLifecycle(VmServiceRuntime probe) async {
    try {
      final s = await probe.evaluateString('WidgetsBinding.instance.lifecycleState?.name ?? ""');
      return (s == null || s.isEmpty) ? null : s;
    } on Object {
      return null;
    }
  }

  /// Probe the logical viewport, retrying past a blank first frame until
  /// [timeoutMs]. The implicit view is asked first (no node needed); a
  /// selected node is the fallback. On failure the last error is kept so the
  /// agent sees the real reason instead of a guess.
  Future<({({double w, double h, double dpr})? viewport, Object? lastError})> _probeViewportWithRetry(
    VmServiceRuntime probe,
    int timeoutMs,
    void Function(int, String?)? onProgress, {
    Duration delay = const Duration(milliseconds: 250),
  }) async {
    final reader = SceneReader(InspectorClient(probe), probe);
    final resolver = CoordinateResolver(probe);
    final start = DateTime.now();
    final deadline = start.add(Duration(milliseconds: timeoutMs));
    var nextUpdate = start.add(const Duration(seconds: 15));
    var first = true;
    Object? lastError;
    while (first || DateTime.now().isBefore(deadline)) {
      first = false;
      try {
        final vp = await resolver.resolveViewportNodeFree();
        if (vp.w > 0 && vp.h > 0) {
          return (viewport: (w: vp.w, h: vp.h, dpr: vp.dpr), lastError: null);
        }
        lastError = 'implicit view reports a zero-sized viewport';
      } on Object catch (e) {
        lastError = e;
      }
      try {
        final scene = await reader.readSummary();
        try {
          final probeId = scene.firstAddressableId();
          if (probeId != null) {
            final vp = await resolver.resolveViewport(scene, probeId);
            return (viewport: (w: vp.w, h: vp.h, dpr: vp.dpr), lastError: null);
          }
          lastError = 'tree read ok but no addressable node yet';
        } finally {
          await scene.dispose();
        }
      } on Object catch (e) {
        // Inspector not ready yet — common in the first frames after a fresh
        // launch (getRootWidgetTree returns null). Keep retrying until deadline.
        lastError = e;
      }
      final now = DateTime.now();
      if (onProgress != null && now.isAfter(nextUpdate)) {
        onProgress(now.difference(start).inSeconds, 'waiting for first frame');
        nextUpdate = now.add(const Duration(seconds: 15));
      }
      if (now.add(delay).isBefore(deadline)) {
        await Future<void>.delayed(delay);
      } else {
        break;
      }
    }
    return (viewport: null, lastError: lastError);
  }

  /// How long attach waits for the XCTest runner to read a system surface over the app before it answers without one.
  static const _coverRunnerWait = Duration(seconds: 30);

  static const _coverPoll = Duration(seconds: 2);

  /// The system surface over a not-resumed app, polled until one with content reads; waits at most [_coverRunnerWait] while the XCTest runner starts, since the bridge reader cannot see an alert.
  Future<NativeSurface?> _readCover(AppSession app, NativeRunnerStart? start) async {
    final waited = Stopwatch()..start();
    while (true) {
      CallProgress.enter(
          'reading the system surface over the app${start == null || start.done ? '' : ' (${start.phase})'}',
          key: 'attach');
      await app.refreshSceneMode().timeout(AppSession.surfaceReadTimeout, onTimeout: () {});
      final surface = await app.readNativeSurface();
      if (surface != null || app.sceneMode != SceneMode.native) return surface;
      if (start == null || waited.elapsed >= _coverRunnerWait) return null;
      if (start.done) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        await app.refreshSceneMode().timeout(AppSession.surfaceReadTimeout, onTimeout: () {});
        return app.readNativeSurface();
      }
      await Future<void>.delayed(_coverPoll);
    }
  }

  String _coveredWarning(String lifecycle, NativeSurface? surface, {required bool skipped}) =>
      'the app is $lifecycle: ${surface == null ? 'a system surface or another app' : 'a system surface'} is over it'
      '${skipped ? ', so awaitSettle and returnScene were skipped' : ''}'
      '${surface == null ? '; get_scene reads it, then tap its button by text' : ''}';

  Future<String> _renderScene(GlintSession session) =>
      session.withScene((s) async => const PlainTextSceneRenderer().render(s));

  /// AVDs that exist on this host but run nowhere, which `attach device:"<name>"` boots.
  Future<List<String>> _idleAvds(String adbPath) async {
    final avds = Avds(adbPath: adbPath);
    final all = await avds.list();
    if (all.isEmpty) return const [];
    final running = {
      for (final serial in await avds.runningSerials()) await avds.avdOf(serial),
    };
    return [
      for (final a in all)
        if (!running.contains(a)) a
    ];
  }

  String _dryRunSummary(DiscoveryResult scan, List<AttachRecord> history, List<String> idleAvds) {
    final deviceClaims = claims ?? DeviceClaims();
    return [
      'apps (${scan.vmUris.length}):',
      for (final u in scan.vmUris) '  $u',
      'devices (${scan.choices.length}):',
      for (final d in scan.choices)
        '  ${d.id}  (${[
          d.name,
          if (d.osVersion != null) d.osVersion!,
          d.platform.name,
          if (d.idle) 'idle, attach wakes it',
          if (deviceClaims.heldByOther(d.id) case final c?) 'driven by ${c.describe}',
        ].join(", ")})',
      if (idleAvds.isNotEmpty) 'AVDs not running (attach device:"<name>" boots one): ${idleAvds.join(', ')}',
      'history (${history.length}):',
      for (final r in history)
        '  ${r.label}  (${[
          r.deviceName ?? r.deviceId,
          if (r.projectGone) 'project folder gone' else if (r.launchable) 'launchable' else 'no projectDir',
          _ago(r.lastSeen),
        ].join(", ")})',
    ].join('\n');
  }

  /// Boot [deviceId] (or pick a signing team for a phone), `flutter run` [projectDir] on it, track the process, and return its VM URI (or a ready error).
  Future<({Uri? vmUri, String? deviceId, StructuredResponse? error})> _launchProject(
    GlintSession session, {
    required String projectDir,
    required String deviceId,
    required DevicePlatform platform,
    required List<String> notes,
    String? signingTeam,
    void Function(int, String?)? onProgress,
    String? osVersion,
  }) async {
    const launcher = AppLauncher();
    final phone = platform == DevicePlatform.ios && isPhysicalIosUdid(deviceId);
    ({Uri? vmUri, String? deviceId, StructuredResponse? error}) failed(StructuredResponse error) =>
        (vmUri: null, deviceId: null, error: error);
    SigningChoice? signing;
    if (phone) {
      final busy = await flutterRunsOn(deviceId);
      if (busy.isNotEmpty) {
        return failed(StructuredResponse.error(
          summary: 'another flutter run is debugging $deviceId, and a phone runs one debug session at a time',
          errorKind: GlintErrorKind.deviceBusy,
          detail: busy.map((r) => 'pid ${r.pid} in ${r.dir}').join('; '),
          nextSteps: [
            'attach to the app it runs instead: attach device:"$deviceId"',
            'or stop that run first (kill_app if this session started it; otherwise ask whoever owns it)',
          ],
        ).mergeData({
          'flutterRuns': [
            for (final r in busy) {'pid': r.pid, 'dir': r.dir}
          ]
        }));
      }
      final major = int.tryParse(RegExp(r'\d+').firstMatch(osVersion ?? '')?.group(0) ?? '');
      if (major == null || major >= _firstTunnelIos) {
        final woken = await _wakePhone(deviceId, onProgress);
        if (woken.error case final error?) {
          if (major != null) return failed(error);
          notes.add('could not check the iPhone before launching (${woken.why})');
        }
      }
      onProgress?.call(0, 'choosing a signing team for $deviceId');
      try {
        signing = await pickSigningTeam(projectDir, deviceId, requested: signingTeam);
      } on SigningUndecided catch (e) {
        return failed(StructuredResponse.error(
          summary: 'several teams could sign $projectDir for the phone, and nothing says which',
          errorKind: GlintErrorKind.signingFailed,
          detail: 'teams with a certificate on this Mac: ${e.teams.join(', ')}'
              '${e.projectTeam == null ? '' : '; the project names ${e.projectTeam}, which has none here'}',
          nextSteps: ['attach again with signingTeam:"<team>", one of ${e.teams.join(', ')}'],
        ).mergeData({'teams': e.teams}));
      }
      notes.add('signed with team ${signing.team} because ${signing.why}'
          '${signing.others.isEmpty ? '' : '; signingTeam:"<team>" picks another (${signing.others.join(', ')})'}');
    } else {
      onProgress?.call(0, 'booting $deviceId');
      final bootErr = await launcher.ensureBooted(platform, deviceId);
      if (bootErr != null) {
        return failed(StructuredResponse.error(
          summary: 'could not boot device $deviceId',
          errorKind: GlintErrorKind.backendToolError,
          detail: bootErr,
        ));
      }
    }
    onProgress?.call(0, 'running flutter run');
    if (phone) unawaited(warmUpOcr());
    final replaced = session.appFor(deviceId);
    replaced?.expectExit();
    var launched = false;
    final watcher = phone ? LocalNetworkPromptWatcher(deviceId) : null;
    try {
      final r = await launcher.launchApp(
        projectDir: projectDir,
        deviceId: deviceId,
        timeout: Duration(milliseconds: session.config.launchTimeoutMs),
        onProgress: onProgress,
        environment: signing == null || signing.team == projectTeam(projectDir)
            ? null
            : {'FLUTTER_XCODE_DEVELOPMENT_TEAM': signing.team},
        whileWaiting: watcher?.check,
      );
      launched = true;
      session.registerLaunchedApp(deviceId, r.process);
      if (signing != null) rememberTeam(signing.team);
      await watcher?.afterLaunch();
      if (watcher?.answered case final q?) {
        notes.add('answered "Allow" on the prompt "$q": a debug build needs it for glint to find its VM service');
      }
      return (vmUri: r.uri, deviceId: deviceId, error: null);
    } on LaunchError catch (e) {
      final detail = [e.message, if (e.logTail != null) '\n${e.logTail}'].join();
      await replaced?.explainDrop();
      final stopped = replaced != null && !replaced.deviceMode && !replaced.isLive;
      final stoppedNote = stopped ? '; ${replaced.label}, which was running on $deviceId, was stopped for it' : '';
      final reopen = [
        if (stopped)
          if (replaced.bundleId ?? replaced.package case final id?)
            'go back to the app that was running: attach device:"$deviceId" launch:"$id"',
      ];
      if (e.signing) {
        return failed(StructuredResponse.error(
          summary:
              'Xcode could not sign $projectDir for the phone${signing == null ? '' : ' with team ${signing.team}'}$stoppedNote',
          errorKind: GlintErrorKind.signingFailed,
          detail: detail,
          nextSteps: [
            if (signing != null && signing.others.isNotEmpty)
              'attach again with signingTeam:"<team>", one of ${signing.others.join(', ')}',
            'if another team owns the bundle id, give the app a bundle id of your own in Xcode (Runner > Signing & Capabilities)',
            ...reopen,
          ],
        ).mergeData({
          'teams': [if (signing != null) signing.team, ...?signing?.others]
        }));
      }
      return failed(StructuredResponse.error(
        summary: 'failed to launch $projectDir$stoppedNote',
        errorKind: GlintErrorKind.targetNotFound,
        detail: detail,
        nextSteps: [
          if (phone && watcher?.answered == null)
            'if the phone shows a local network prompt, a debug build needs "Allow" before its VM service can be found',
          if (detail.contains('INSUFFICIENT_STORAGE'))
            'the device is out of storage: uninstall apps or wipe its data (Android Studio > Device Manager > Wipe Data), then attach again'
          else
            'read detail for the full build log tail',
          'raise the wait for slow builds: config set launchTimeoutMs <ms>',
          ...reopen,
        ],
      ));
    } finally {
      replaced?.settleExit(failed: !launched);
      await watcher?.close();
    }
  }

  /// Steps to bring a closed app back on [deviceId]: reopen the installed build first, then rebuild.
  List<String> _relaunchSteps(GlintSession session, String deviceId) {
    final rec = session.attachHistory
        .load()
        .where((r) => r.deviceId == deviceId && r.projectDir != null && flutterAppProblem(r.projectDir!) == null)
        .firstOrNull;
    if (rec == null) return const [];
    return [
      if (rec.bundleId != null)
        'if the app closed on $deviceId, reopen it in seconds: attach device:"$deviceId" launch:"${rec.bundleId}"',
      '${rec.bundleId == null ? "if the app closed on $deviceId, rebuild" : "or rebuild"} it: attach device:"$deviceId" launch:"${rec.projectDir}"',
    ];
  }

  /// Reopen the installed [appId] without a rebuild and return its VM URI (or a ready error).
  Future<({Uri? vmUri, String? deviceId, StructuredResponse? error, bool reopened})> _openInstalled(
    GlintSession session,
    DiscoveryResult scan,
    String appId,
    String? deviceArg,
    String? platformArg,
    String? adbResolved,
    void Function(int, String?)? onProgress,
  ) async {
    final remembered = session.attachHistory
        .load()
        .where((r) => r.bundleId == appId && (deviceArg == null || r.deviceId == deviceArg))
        .firstOrNull;
    final named = deviceArg == null ? null : scan.devices.where((d) => d.id == deviceArg).firstOrNull;
    final platform = _platformFromArg(platformArg) ??
        named?.platform ??
        (deviceArg == null ? _platformFromName(remembered?.platform ?? '') : null) ??
        (deviceArg != null && deviceArg.startsWith('emulator-')
            ? DevicePlatform.android
            : deviceArg != null || scan.devicesFor(DevicePlatform.ios).isNotEmpty
                ? DevicePlatform.ios
                : DevicePlatform.android);
    final rememberedBooted =
        remembered != null && scan.devices.any((d) => d.id == remembered.deviceId && d.platform == platform);
    final deviceId = deviceArg ?? (rememberedBooted ? remembered.deviceId : _firstBootedId(scan, platform));
    if (deviceId == null) {
      return (
        vmUri: null,
        deviceId: null,
        error: StructuredResponse.error(
          summary: 'no ${platform.name} device to open $appId on',
          errorKind: GlintErrorKind.targetNotFound,
          nextSteps: const ['boot a device, or pass device:"<udid/serial>"'],
        ),
        reopened: false,
      );
    }
    if (platform == DevicePlatform.android && adbResolved == null) {
      return (vmUri: null, deviceId: null, error: _adbMissing(), reopened: false);
    }

    List<String> rebuild(String lead) => [
          for (final r in session.attachHistory
              .load()
              .where((r) => r.bundleId == appId && r.projectDir != null && flutterAppProblem(r.projectDir!) == null)
              .take(1))
            '$lead: attach device:"$deviceId" launch:"${r.projectDir}"',
        ];
    ({Uri? vmUri, String? deviceId, StructuredResponse? error, bool reopened}) failed(
      String summary,
      GlintErrorKind kind, {
      String? detail,
      List<String> nextSteps = const [],
    }) =>
        (
          vmUri: null,
          deviceId: null,
          error: StructuredResponse.error(
            summary: summary,
            errorKind: kind,
            detail: detail,
            nextSteps: nextSteps,
          ),
          reopened: false,
        );

    final launcher = InstalledAppLauncher(adbPath: adbResolved ?? 'adb');
    if (platform == DevicePlatform.ios) {
      if (isPhysicalIosUdid(deviceId) || !await launcher.isSimulator(deviceId)) {
        return failed(
          '$deviceId is a physical iOS device, which cannot reopen a debug build',
          GlintErrorKind.invalidArgument,
          detail:
              'a debug build on a physical iPhone only runs under a debugger, so it has no VM service after a plain open',
          nextSteps: [
            ...rebuild('run it under flutter run'),
            'or start it with flutter run from a shell, then call attach',
          ],
        );
      }
      onProgress?.call(0, 'booting $deviceId');
      final bootErr = await const AppLauncher().ensureBooted(platform, deviceId);
      if (bootErr != null) {
        return failed('could not boot device $deviceId', GlintErrorKind.backendToolError, detail: bootErr);
      }
    }

    try {
      final runningPid = await launcher.runningPid(platform: platform, deviceId: deviceId, appId: appId);
      if (runningPid != null) {
        if (platform == DevicePlatform.ios) {
          return await _frontRunning(session, scan, launcher, deviceId, appId, failed);
        }
        throw InstalledLaunchError(InstalledLaunchFailure.alreadyRunning, '$appId is already running on $deviceId');
      }
      final projectDir = session.attachHistory
          .load()
          .where((r) => r.bundleId == appId && r.projectDir != null && flutterAppProblem(r.projectDir!) == null)
          .firstOrNull
          ?.projectDir;
      if (projectDir == null) {
        return failed(
          'glint does not know where $appId is built from',
          GlintErrorKind.invalidArgument,
          detail:
              'a reopened app has no expression compiler of its own, so glint pairs it with flutter attach in its project folder, which it learns the first time it attaches the app',
          nextSteps: const [
            'run it once with attach launch:"<project folder>", after which launch:"<app id>" reopens it in seconds'
          ],
        );
      }
      final vmUri = await launcher.open(
        platform: platform,
        deviceId: deviceId,
        appId: appId,
        timeout: Duration(milliseconds: min(session.config.launchTimeoutMs, 30000)),
        onProgress: onProgress,
      );
      onProgress?.call(0, 'starting flutter attach for the expression compiler');
      final tools = await const AppLauncher().launchApp(
        projectDir: projectDir,
        deviceId: deviceId,
        attachTo: vmUri,
        timeout: Duration(milliseconds: min(session.config.launchTimeoutMs, 90000)),
        poll: const Duration(seconds: 1),
        onProgress: onProgress,
      );
      session.registerLaunchedApp(deviceId, tools.process);
      return (vmUri: tools.uri, deviceId: deviceId, error: null, reopened: true);
    } on LaunchError catch (e) {
      return failed(
        'the app opened, but flutter attach could not pair with it',
        GlintErrorKind.backendToolError,
        detail: [e.message, if (e.logTail != null) '\n${e.logTail}'].join(),
        nextSteps: ['check the build output in detail', ...rebuild('or rebuild it')],
      );
    } on InstalledLaunchError catch (e) {
      return switch (e.failure) {
        InstalledLaunchFailure.notInstalled => failed(e.message, GlintErrorKind.targetNotFound, nextSteps: [
            'the id must match the installed app exactly (the iOS bundle id or the Android applicationId)',
            ...rebuild('to build and install it'),
          ]),
        InstalledLaunchFailure.alreadyRunning => failed(e.message, GlintErrorKind.invalidArgument,
            nextSteps: ['it is open already, so attach to it: attach device:"$deviceId"']),
        InstalledLaunchFailure.toolFailed => failed(e.message, GlintErrorKind.backendToolError,
            detail: e.detail,
            nextSteps: ['check the device is booted and reachable, then retry', ...rebuild('or rebuild it')]),
        InstalledLaunchFailure.noVmService => failed(e.message, GlintErrorKind.targetNeverReady,
              detail: 'only a debug build starts a VM service; a profile or release build cannot be attached',
              nextSteps: [
                'if it crashed on start, read the device log, then retry',
                ...rebuild('to run a debug build'),
              ]),
      };
    }
  }

  /// An [appId] already running on simulator [deviceId]: brings it to the front and returns the VM it already serves, so attach carries on as for any running app.
  Future<({Uri? vmUri, String? deviceId, StructuredResponse? error, bool reopened})> _frontRunning(
    GlintSession session,
    DiscoveryResult scan,
    InstalledAppLauncher launcher,
    String deviceId,
    String appId,
    ({Uri? vmUri, String? deviceId, StructuredResponse? error, bool reopened}) Function(
      String summary,
      GlintErrorKind kind, {
      String? detail,
      List<String> nextSteps,
    }) failed,
  ) async {
    await launcher.bringToFront(deviceId, appId);
    final pooled = session.findApp(appId);
    Uri? vmUri = pooled != null && pooled.isLive && pooled.device.id == deviceId ? pooled.vmUri : null;
    if (vmUri == null) {
      final running = await DeviceDiscovery(adbPath: launcher.adbPath).describeRunningApps(scan);
      final onDevice = running.where((r) => r.deviceId == deviceId).toList();
      final named = onDevice.where((r) => r.bundleId == appId).toList();
      final hits = named.isNotEmpty ? named : onDevice.where((r) => r.bundleId == null).toList();
      vmUri = hits.length == 1 ? hits.single.vmUri : null;
    }
    if (vmUri == null) {
      return failed(
        '$appId is running on $deviceId and is now in front, but glint found no Dart VM service for it',
        GlintErrorKind.targetNotFound,
        detail: 'only a debug build run by `flutter run` serves one; a build started another way, or a profile or '
            'release build, cannot be attached',
        nextSteps: [
          'attach device:"$deviceId" if its `flutter run` is still going',
          'or run it again: attach device:"$deviceId" launch:"<project folder>"',
        ],
      );
    }
    return (vmUri: vmUri, deviceId: deviceId, error: null, reopened: false);
  }

  /// Launch an explicit project path (app not in history), on [deviceArg] or the single booted device.
  Future<({Uri? vmUri, String? deviceId, StructuredResponse? error})> _launchPath(
    GlintSession session,
    DiscoveryResult scan,
    String path,
    String? deviceArg,
    String? platformArg,
    void Function(int, String?)? onProgress,
    List<String> notes,
    String? signingTeam,
  ) async {
    final problem = flutterAppProblem(path);
    if (problem != null) {
      final known = {
        for (final r in session.attachHistory.load())
          if (r.projectDir != null && flutterAppProblem(r.projectDir!) == null) r.projectDir!,
      };
      return (
        vmUri: null,
        deviceId: null,
        error: StructuredResponse.error(
          summary: 'no Flutter app at "$path"',
          errorKind: GlintErrorKind.invalidArgument,
          detail: problem,
          nextSteps: [
            'pass the root of the app to run: the folder with its pubspec.yaml and lib/main.dart',
            for (final dir in known.take(3)) 'launched before: attach launch:"$dir"',
          ],
        ),
      );
    }
    final named = deviceArg == null ? null : scan.devices.where((d) => d.id == deviceArg).firstOrNull;
    final platform = _platformFromArg(platformArg) ??
        named?.platform ??
        (deviceArg != null && deviceArg.startsWith('emulator-') ? DevicePlatform.android : DevicePlatform.ios);
    final deviceId = deviceArg ?? _firstBootedId(scan, platform);
    if (deviceId == null) {
      return (
        vmUri: null,
        deviceId: null,
        error: StructuredResponse.error(
          summary: 'no device to launch on',
          errorKind: GlintErrorKind.targetNotFound,
          nextSteps: const ['boot a device, or pass device:"<udid/serial>"'],
        ),
      );
    }
    return _launchProject(session,
        projectDir: path,
        deviceId: deviceId,
        platform: platform,
        notes: notes,
        signingTeam: signingTeam,
        onProgress: onProgress,
        osVersion: scan.phoneOsVersion(deviceId));
  }

  String? _inputOf(DeviceTarget device) => switch (device) {
        IosSimulator(:final runner) => runner != null ? 'xctest' : 'bridge',
        AndroidDevice(:final server) => server != null ? 'server' : 'adb',
        IosDevice() => 'device hub',
      };

  /// Says which backend the rebuilt session really uses, since an Android server that fails to start falls back to adb.
  String _reattached(({String deviceId, String label, String from, String to}) r, DeviceTarget now) {
    final actual = r.to.startsWith('input ') ? 'input ${now.route.name}' : _inputOf(now);
    return actual == r.to
        ? 're-attached ${r.label} on ${r.to} (was ${r.from})'
        : 're-attached ${r.label}, but input still uses $actual: ${r.to} did not start (see warnings)';
  }

  /// The input backend [args] ask for when it differs from the one [device] was attached with, so a re-attach rebuilds instead of switching.
  ({String from, String to})? _backendChange(AppSession app, Map<String, Object?> args) {
    final device = app.device;
    final ios = args['iosBackend'] as String?;
    final now = _inputOf(device);
    if (device is IosSimulator && ios != null && ios != now) return (from: now!, to: ios);
    final legacy = switch (args['iosInput']) {
      'flutter' => InputRoute.app,
      'dtuhid' when device is IosDevice => InputRoute.device,
      _ => null
    };
    final route = InputRoute.parse(args['input'] as String?) ?? legacy;
    if (route != null && !app.deviceMode && route != device.route) {
      return (from: 'input ${device.route.name}', to: 'input ${route.name}');
    }
    final input = args['androidInput'] as String?;
    if (device is AndroidDevice && input != null && input != 'auto' && input != now) return (from: now!, to: input);
    return null;
  }

  StructuredResponse _lead(StructuredResponse r, String lead, List<String> firstSteps,
          {List<String> notes = const []}) =>
      StructuredResponse(
        summary: '$lead; ${r.summary}',
        warnings: [...notes, ...r.warnings],
        nextSteps: [...firstSteps, ...r.nextSteps],
        data: r.data,
        isError: r.isError,
        textOnly: r.textOnly,
        imagePaths: r.imagePaths,
      );

  StructuredResponse _bootFailure(String avd, AvdBootError e, {bool running = false}) => StructuredResponse.error(
        summary: '${running ? 'could not use the running' : 'could not boot'} $avd: ${e.summary}',
        errorKind: e.errorKind ?? GlintErrorKind.backendToolError,
        detail: e.detail,
        nextSteps: e.nextSteps.isNotEmpty
            ? e.nextSteps
            : const [
                '`attach dryRun:true` lists what is running',
                'check the AVD starts from Android Studio\'s device manager'
              ],
      );

  /// Builds a 15s-cadence progress sink from the request's progress token, or null.
  void Function(int, String?)? _progressSink(GlintSession session, CallToolRequest request) {
    final token = request.meta?.progressToken;
    final notifier = session.progressNotifier;
    if (token == null || notifier == null) return null;
    final totalSec = session.config.launchTimeoutMs / 1000;
    return (elapsedSec, phase) => notifier(ProgressNotification(
          progressToken: token,
          progress: elapsedSec,
          total: totalSec,
          message: phase == null ? 'launching… (${elapsedSec}s)' : '$phase (${elapsedSec}s)',
        ));
  }

  /// Most-recent launchable history record for [deviceId].
  AttachRecord? _historyForDevice(GlintSession session, String deviceId) {
    for (final r in session.attachHistory.load()) {
      if (r.deviceId == deviceId && r.launchable && !r.projectGone) return r;
    }
    return null;
  }

  /// Report "no app running" + previous launches and booted sims to pick from; errors only when there's nothing to offer.
  StructuredResponse _offerLaunch(
    GlintSession session,
    DiscoveryResult scan, {
    String? prefix,
  }) {
    final history = session.attachHistory.load();
    final launchable = history.where((r) => r.launchable && !r.projectGone).toList();

    if (launchable.isEmpty && scan.choices.isEmpty) {
      return StructuredResponse.error(
        summary: prefix ?? 'no app running, and nothing in history to start',
        errorKind: GlintErrorKind.targetNotFound,
        detail: history.isEmpty
            ? 'attach to a running app once and glint will remember it'
            : 'remembered apps have no tracked project dir',
        nextSteps: const [
          'start a Flutter app (flutter run), then call attach',
          'or attach in device mode (mode:"device") to drive a sim directly',
        ],
      );
    }

    return StructuredResponse(
      summary: prefix ?? 'no app running',
      nextSteps: [
        for (final r in launchable.take(5))
          'attach device:"${r.deviceId}"  → ${r.label} · '
              '${r.deviceName ?? r.platform} · ${_ago(r.lastSeen)}',
        for (final d in scan.choices)
          'attach mode:"device" device:"${d.id}"  (${d.name}${d.idle ? ', idle: attach wakes it' : ''}) · '
              'drive the ${d.physical ? 'phone' : 'sim'}, no app',
      ],
      data: {
        'nothingRunning': true,
        'previousLaunches': [for (final r in launchable.take(10)) r.toJson()],
        'bootedDevices': [for (final d in scan.devices) d.toJson()],
        if (scan.choices.any((d) => d.idle))
          'idlePhones': [
            for (final d in scan.choices)
              if (d.idle) d.toJson()
          ],
      },
    );
  }

  String _tildePath(String path) {
    final home = Platform.environment['HOME'];
    return home != null && path.startsWith('$home/') ? '~${path.substring(home.length)}' : path;
  }

  String? _basename(String? path) {
    if (path == null || path.isEmpty) return null;
    final parts = path.replaceAll('\\', '/').split('/').where((p) => p.isNotEmpty).toList();
    return parts.isEmpty ? null : parts.last;
  }

  DevicePlatform? _platformFromName(String name) => switch (name) {
        'ios' => DevicePlatform.ios,
        'android' => DevicePlatform.android,
        _ => null,
      };

  String? _firstBootedId(DiscoveryResult scan, DevicePlatform platform) {
    final candidates = scan.devicesFor(platform);
    return candidates.isEmpty ? null : candidates.first.id;
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes}m ago';
    if (d.inHours < 24) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }

  /// A "needs selection" reply: not an error, but glint can't pick for the
  /// agent. Lists the candidates so the agent re-calls with an explicit choice.
  StructuredResponse _selection(
    String summary,
    DiscoveryResult d, {
    List<RunningApp>? running,
    GlintSession? session,
    List<String> leadSteps = const [],
    String? onDevice,
  }) {
    final pooled = session?.apps ?? const <AppSession>[];
    final here = onDevice == null || running == null ? running : running.where((r) => r.deviceId == onDevice).toList();
    final elsewhere = onDevice == null || running == null
        ? const <RunningApp>[]
        : running.where((r) => r.deviceId != onDevice).toList();
    return StructuredResponse(
      summary: summary,
      nextSteps: [
        ...leadSteps,
        if (here != null)
          for (final r in here)
            r.label != null && here.where((o) => o.label == r.label).length > 1
                ? 'attach vmUri:"${r.vmUri}"  (${r.label} on ${r.deviceName ?? r.deviceId ?? "device unknown"})'
                : r.label != null
                    ? 'attach app:"${r.label}"  (${r.deviceName ?? r.deviceId ?? "device unknown"})'
                    : r.deviceId != null
                        ? 'attach device:"${r.deviceId}"  (${r.deviceName ?? r.platform?.name ?? ""}, app name unknown)'
                        : 'attach vmUri:"${r.vmUri}"  (device not correlated)',
        if (elsewhere.isNotEmpty)
          'not on $onDevice, so only if you mean another device: '
              '${elsewhere.map((r) => '"${r.label ?? r.vmUri}" (${r.deviceName ?? r.deviceId ?? "device unknown"})').join(", ")}',
        if (running == null)
          for (final u in d.vmUris) 'vmUri: "$u"',
        if (onDevice == null)
          for (final dev in d.choices)
            'device: "${dev.id}"  (${dev.name}, ${dev.platform.name}${dev.idle ? ', idle: attach wakes it' : ''})',
        for (final a in pooled) 'already attached: app:"${a.label}" on ${a.deviceName ?? a.id}',
      ],
      data: {
        'needsSelection': true,
        'apps': running != null ? [for (final r in running) r.toJson()] : [for (final u in d.vmUris) u.toString()],
        'devices': [for (final dev in d.choices) dev.toJson()],
        if (session != null) 'attached': session.appsJson(),
      },
    );
  }

  /// `package:acme_pay/main.dart` → `acme_pay`. Null for non-package URIs.
  String? _packageName(String? rootLibUri) {
    final u = rootLibUri == null ? null : Uri.tryParse(rootLibUri);
    return (u?.scheme == 'package' && u!.pathSegments.isNotEmpty) ? u.pathSegments.first : null;
  }

  DevicePlatform? _platformFromArg(String? arg) => switch (arg) {
        'ios' => DevicePlatform.ios,
        'android' => DevicePlatform.android,
        _ => null,
      };

  DevicePlatform? _platformFromOs(String? os) => switch (os?.toLowerCase()) {
        'ios' => DevicePlatform.ios,
        'android' => DevicePlatform.android,
        _ => null,
      };
}

/// The reply when the viewport never probed: a native layer over the app when it is not resumed, else the geometry reason.
StructuredResponse probeFailureResponse({
  required String? lifecycle,
  required Object? lastError,
  required int timeoutMs,
}) {
  if (lifecycle != null && lifecycle != 'resumed') {
    return StructuredResponse.error(
      summary: 'attached to the VM, but the app is $lifecycle: a native layer '
          '(permission alert, sheet, or the lock screen) is over it, so no '
          'frame could be probed',
      errorKind: GlintErrorKind.appNotResumed,
      detail: 'lifecycle is $lifecycle after ${timeoutMs}ms'
          '${lastError != null ? "; last probe error: $lastError" : ""}',
      nextSteps: const [
        'device op:screenshot udid:<udid> shows what is on top',
        'attach mode:"device", tap x,y (screenshot pixels) to dismiss it, '
            'then attach again',
        'if it is the lock screen, hardware_button unlock first',
      ],
    );
  }
  return StructuredResponse.error(
    summary: 'attached to the VM but could not probe the iOS viewport',
    errorKind: GlintErrorKind.geometryResolveError,
    detail: 'no viewport probe succeeded within ${timeoutMs}ms'
        '${lastError != null ? " — last probe error: $lastError" : " — no frame rendered yet"}',
    nextSteps: const [
      'wait for the first screen to render, then call attach again',
      'if a native dialog (permission, sheet) is up, dismiss it: '
          'device op:screenshot to see it, then attach mode:"device" and tap it',
      'raise the ceiling for slow launches: config set attachProbeTimeoutMs <ms>',
    ],
  );
}
