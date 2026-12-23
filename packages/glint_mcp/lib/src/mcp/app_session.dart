import 'dart:async';
import 'dart:io';

import 'package:vm_service/vm_service.dart' show Event, EventKind, SentinelException, VmService;

import '../../interaction.dart';
import '../../observability.dart';
import '../../perception.dart';
import '../../semantic.dart';
import '../interaction/emulator_control.dart' show EmulatorControl, EmulatorInstance;
import '../runtime/app_agent.dart';
import '../runtime/flutter_runtime.dart';
import '../runtime/vm_service_runtime.dart';
import 'app_news.dart';
import 'camera_hint.dart';
import 'capture_ring.dart';

/// Whether an app is read through the Flutter VM tree or the native OS AX tree.
enum SceneMode { flutter, native }

/// What an app answered when asked to show or hide touches; [errorKind] is set when it could not.
class TouchesOutcome {
  const TouchesOutcome(this.on,
      {this.system = false, this.systemDetail, this.errorKind, this.detail, this.nextSteps = const []});

  final bool on;

  /// Whether the device draws every real touch too (system dialogs, other apps, recordings), not just the Flutter app.
  final bool system;

  /// Why the device does not draw them, when touches are on.
  final String? systemDetail;
  final GlintErrorKind? errorKind;
  final String? detail;
  final List<String> nextSteps;

  bool get failed => errorKind != null;

  /// Where touches show, for a reply line.
  String get describe => !on
      ? 'hidden'
      : system
          ? 'shown everywhere (the device draws every touch, system dialogs and recordings included)'
          : 'shown in the Flutter app${systemDetail == null ? '' : '; not outside it: $systemDetail'}';

  Map<String, Object?> toJson() => {
        'on': on,
        if (system) 'system': true,
        if (errorKind != null) 'errorKind': errorKind!.name,
        if (detail != null) 'detail': detail,
      };
}

/// Runs [operation] with [app]'s exit expected while it runs, and no longer once it [failed].
Future<T> expectingExit<T>(AppSession? app, Future<T> Function() operation, {bool Function(T)? failed}) async {
  app?.expectExit();
  var ok = false;
  try {
    final result = await operation();
    ok = !(failed?.call(result) ?? false);
    return result;
  } finally {
    app?.settleExit(failed: !ok);
  }
}

/// Everything one attachment owns: the VM runtime, the device backend, the
/// perception pipeline, app logs, reconnect and lifecycle watchers. A
/// [GlintSession] pools several of these and delegates to the active one.
class AppSession {
  AppSession._({
    required this.device,
    required this.backend,
    required this.deviceMode,
    required this.appLogs,
    this.vmUri,
  })  : sceneMode = deviceMode ? SceneMode.native : SceneMode.flutter,
        attachedAt = DateTime.now() {
    if (backend case final FlutterInputBackend routed) routed.touchLog = touchLog;
    errors = FlutterErrorFeed(projectDir: () => projectDir, packageName: () => package)..listen(appLogs.onEntry);
    _errorAlerts = errors.onNewError.listen((e) {
      cameraHint.see([e.summary]);
      _raise(e.toAlert());
    });
    _cameraLogs = appLogs.onEntry.listen((e) => cameraHint.see([e.content]));
  }

  final cameraHint = CameraHint();
  StreamSubscription<AppLogEntry>? _cameraLogs;

  final _alerts = StreamController<AppAlert>.broadcast(sync: true);
  StreamSubscription<FlutterErrorEntry>? _errorAlerts;

  /// What this app reports on its own: new errors and overflows, failed HTTP requests while [httpFailures] is held, and its connection dropping, coming back or ending.
  Stream<AppAlert> get alerts => _alerts.stream;

  void _raise(AppAlert alert) {
    if (!_alerts.isClosed) _alerts.add(alert);
  }

  /// Polls this app's dart:io HTTP profile for failed requests; idle until a watch holds it.
  late final HttpFailureMonitor httpFailures = HttpFailureMonitor(
    service: () =>
        (runtime is VmServiceRuntime && runtime!.isAttached) ? (runtime! as VmServiceRuntime).rawService : null,
    live: () => isLive,
    onAlert: _raise,
  );

  bool _terminationAnnounced = false;

  /// Whether error text the app shows on screen is noticed, which takes the in-app agent.
  bool get watchesScreenText => switch (runtime) { final rt? => AppAgent.of(rt)?.installed ?? false, null => false };

  /// The errors this app reported since attach.
  late final FlutterErrorFeed errors;

  /// Attached for reading only: tools that change the app or its device are refused.
  bool observeOnly = false;

  /// Which errors the agent has already heard of.
  late final AppNews news = AppNews(errors);

  /// Why the app ended on its own, until it reconnects.
  String? endedReason;

  DateTime? _exitExpectedUntil;

  static const _exitLinger = Duration(seconds: 3);
  static const _exitCeiling = Duration(minutes: 10);

  bool get exitExpected => _exitExpectedUntil?.isAfter(DateTime.now()) ?? false;

  /// Whether the last connection drop was one glint caused, however late it is looked at.
  bool droppedOnPurpose = false;

  /// Why a dropped app's process is gone, while its crash report is still being looked up.
  String? pendingEnd;

  Future<void>? _dropping;

  /// Waits a few seconds for a dropped connection to be explained.
  Future<void> explainDrop() async {
    if (_dropping == null) await Future<void>.delayed(const Duration(milliseconds: 500));
    await _dropping?.timeout(const Duration(seconds: 8), onTimeout: () {});
  }

  /// Says glint is about to stop or restart the app, so that does not read as a crash; end it with [settleExit].
  void expectExit() => _exitExpectedUntil = DateTime.now().add(_exitCeiling);

  /// Ends what [expectExit] started; a [failed] operation expects nothing any more.
  void settleExit({required bool failed}) => _exitExpectedUntil = failed ? null : DateTime.now().add(_exitLinger);

  /// Set by a reload or restart: the next full `get_scene` checks for blank scrollables once even with no new error.
  bool recheckViewports = false;

  /// Extension event kind Flutter posts for each framework error when structured errors are on.
  static const structuredErrorKind = 'Flutter.Error';

  /// Every touch glint sent to this app's device, for drawing onto recordings.
  final touchLog = TouchLog();

  final DeviceTarget device;
  final Uri? vmUri;
  final bool deviceMode;
  final AppLogBuffer appLogs;
  final DateTime attachedAt;
  InteractionBackend backend;
  SceneMode sceneMode;

  FlutterRuntime? runtime;
  InspectorClient? inspector;
  SceneReader? reader;
  CoordinateResolver? resolver;
  Interactor? interactor;
  Semanticizer? semanticizer;
  OverlayEnricher? overlayEnricher;
  InputEnricher? inputEnricher;
  ToggleEnricher? toggleEnricher;
  SemanticsFlagEnricher? flagEnricher;
  TabLabelEnricher? tabEnricher;
  ButtonFactsEnricher? buttonEnricher;
  OpaqueWidgetEnricher? opaqueEnricher;
  InertEnricher? inertEnricher;
  ImageEnricher? imageEnricher;
  MapEnricher? mapEnricher;
  IconEnricher? iconEnricher;
  LinkEnricher? linkEnricher;
  NavigationEnricher? navEnricher;
  PagedViewportEnricher? pagedEnricher;
  ReadinessGate? readinessGate;
  SettleDetector? settleDetector;
  NativeReader? nativeReader;

  /// Native crashes of this app since attach: the simulator's crash reports on iOS, the crash log buffer on Android.
  Future<List<NativeCrash>> nativeCrashes() async {
    final since = attachedAt.subtract(const Duration(seconds: 5));
    final dev = device;
    switch (dev) {
      case IosSimulator():
        final id = bundleId;
        return id == null ? const [] : iosCrashes(bundleId: id, since: since);
      case IosDevice():
        final id = bundleId;
        return id == null ? const [] : phoneCrashes(udid: dev.udid, bundleId: id, since: since);
      case AndroidDevice():
        final reader = nativeReader;
        final pkg = (reader is AndroidNativeReader ? reader.appPackage : null) ?? package;
        return pkg == null
            ? const []
            : androidCrashes(serial: dev.serial, adbPath: dev.adbPath, package: pkg, since: since);
    }
  }

  /// The foreign window in front of the app at the last check (Android, iOS simulator), e.g. a system photo picker.
  String? nativeSurfaceName;

  /// Whether a scene read has ever found a drawn widget tree, which tells a busy app from one that has not started.
  bool hasDrawnFrame = false;

  /// Identity filled in by `attach` once known; used for routing by name.
  String? package;
  String? displayName;
  String? _bundleId;
  String? deviceName;
  String? osVersion;
  int? _processId;

  String? get bundleId => _bundleId;

  set bundleId(String? id) {
    _bundleId = id;
    _recordProcessId();
  }

  void _recordProcessId() {
    final dev = device;
    final id = _bundleId;
    if (dev is! IosSimulator || id == null) return;
    unawaited(const SimControl().appPid(dev.udid, id).then((pid) {
      if (pid != null) _processId = pid;
    }));
  }

  /// The input setup line `attach` judged (OS, Xcode, macOS, backend and verified status), for issue reports.
  String? inputSetup;

  /// Flutter project root behind the app, when attach could resolve it.
  String? projectDir;

  /// Screen signature the last developer hint was issued for (one per screen).
  String? lastHintSignature;

  /// Background screenshots of this device, newest first.
  final CaptureRing captures = CaptureRing();

  /// Log breakpoints armed on this app; they pause its UI isolate when a log line matches.
  late final LogBreakpoints breakpoints = LogBreakpoints(
    pauseApp: () => _isolateCall((service, id) => service.pause(id)),
    resumeApp: () => _isolateCall((service, id) => service.resume(id)),
    capture: _captureForBreakpoint,
    isolatePaused: _isolateIsPaused,
  )..listen(appLogs.onEntry);

  /// Screenshots the paused app, retrying because a capture taken just before (e.g. device op:screenshot) can make the next one fail.
  Future<String?> _captureForBreakpoint() async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(milliseconds: 600));
      final shot = await captureNow('breakpoint');
      if (shot != null) return shot.path;
    }
    return null;
  }

  /// Whether the UI isolate is still paused; false when it is running or collected, true when that cannot be told.
  Future<bool> _isolateIsPaused() async {
    final rt = runtime;
    if (rt == null || !rt.isAttached) return true;
    try {
      final isolate = await rt.rawService.getIsolate(rt.flutterIsolateId).timeout(const Duration(seconds: 5));
      return pauseKinds.contains(isolate.pauseEvent?.kind);
    } on SentinelException {
      return false;
    } on Object {
      return true;
    }
  }

  /// The VM pause kinds that mean the isolate runs no code until resumed.
  static const pauseKinds = {
    EventKind.kPauseStart,
    EventKind.kPauseExit,
    EventKind.kPauseBreakpoint,
    EventKind.kPauseInterrupted,
    EventKind.kPauseException,
  };

  /// Runs a VM call on the UI isolate; returns the failure as text, or null on success.
  Future<String?> _isolateCall(Future<Object?> Function(VmService service, String isolateId) call) async {
    final rt = runtime;
    if (rt == null || !rt.isAttached) return 'not connected to the app\'s VM service';
    try {
      await call(rt.rawService, rt.flutterIsolateId).timeout(const Duration(seconds: 5));
      return null;
    } on Object catch (e) {
      return '$e';
    }
  }

  /// A recording in flight (set by the record tool); stopped on dispose so a crash mid-record does not orphan the simctl/adb process.
  ScreenRecording? activeRecording;

  /// Last lifecycle value the poll saw (`resumed`, `inactive`, `paused`, …).
  String? lastLifecycle;

  /// Wait after a lifecycle change before capturing, so the surface settles.
  int captureSettleMs = 700;

  /// Whether the app draws each touch; carried into every agent this app gets (reconnect, hot restart).
  bool showTouches = false;

  int reconnectCount = 0;
  Timer? _lifecyclePollTimer;
  StreamSubscription<void>? _disconnectSub;
  StreamSubscription<Event>? _structuredErrorSub;
  StreamSubscription<String>? _isolateExitSub;
  String? _agentIsolate;
  String? _errorRunIsolate;
  StreamSubscription<Map<String, Object?>>? _agentErrorSub;
  StreamSubscription<String>? _lifecycleSub;
  bool _disposed = false;

  String get id => device.id;
  DevicePlatform get platform => device.platform;

  /// Best human label for this attachment.
  String get label => displayName ?? package ?? bundleId ?? (deviceMode ? 'device' : 'app');

  /// A live VM (or a device-mode binding, which has nothing to lose).
  bool get isLive => deviceMode || (runtime?.isAttached ?? false);

  /// Connect a Flutter-mode session: attach the VM and build the pipeline.
  static Future<AppSession> connect({
    required Uri vmUri,
    required DeviceTarget device,
    required FlutterRuntime Function() runtimeFactory,
    int appLogCapacity = 500,
    bool showTouches = false,
    AppLogBuffer? appLogs,
  }) async {
    final app = AppSession._(
      device: device,
      backend: device.createBackend(),
      deviceMode: false,
      appLogs: appLogs ?? AppLogBuffer(capacity: appLogCapacity),
      vmUri: vmUri,
    )..showTouches = showTouches;
    await app._bind(runtimeFactory);
    await app._restoreStaleSystemTouches();
    return app;
  }

  /// Bind an OS-level device with no Flutter VM; an iPhone, and a simulator with a runner, also read the screen's text.
  static AppSession bindDevice({required DeviceTarget device}) {
    final app = AppSession._(
      device: device,
      backend: device.createBackend(),
      deviceMode: true,
      appLogs: AppLogBuffer(),
    );
    if (device case IosSimulator(:final runner?, :final pixelsPerPoint)) {
      app.nativeReader = app._runnerReader(runner, device, pixelsPerPoint);
    } else if (device is IosDevice) {
      app.nativeReader = app._ocrReader(device);
    }
    return app;
  }

  OcrNativeReader _ocrReader(IosDevice dev) => OcrNativeReader(
        capture: () async {
          final shot = await backend.screenshot('${Directory.systemTemp.path}/glint-native-${dev.udid}.png');
          return shot.error == null ? shot.path : null;
        },
        recognize: readText,
        devicePixelRatio: () => dev.devicePixelRatio,
      );

  /// True when [query] names this session: device id, app identity, or a
  /// case-insensitive prefix of the app or device name.
  bool matches(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return false;
    if (id.toLowerCase() == q) return true;
    for (final s in [package, displayName, bundleId, deviceName]) {
      if (s == null) continue;
      final v = s.toLowerCase();
      if (v == q || v.startsWith(q)) return true;
    }
    return false;
  }

  Map<String, Object?> toJson({bool active = false}) => {
        'device': id,
        'platform': platform.name,
        if (deviceName != null) 'deviceName': deviceName,
        if (!deviceMode) 'app': label,
        if (package != null) 'package': package,
        if (bundleId != null) 'bundleId': bundleId,
        if (projectDir != null) 'project': projectDir,
        'mode': deviceMode ? 'device' : 'flutter',
        if (vmUri != null) 'vmUri': vmUri.toString(),
        'live': isLive,
        if (active) 'active': true,
      };

  Future<void> _bind(FlutterRuntime Function() runtimeFactory) async {
    final rt = runtimeFactory();
    await rt.attach(vmUri!);

    final insp = InspectorClient(rt);
    final rd = SceneReader(insp, rt)..onDrawnTree = () => hasDrawnFrame = true;
    final res = CoordinateResolver(rt);
    final sem = Semanticizer();

    runtime = rt;
    AppAgent.of(rt)?.showTouches = showTouches;
    if (backend case final FlutterInputBackend routed) routed.runtime = rt;
    inspector = insp;
    reader = rd;
    resolver = res;
    interactor = Interactor(backend: backend, resolver: res)..rereadScene = rd.readSummary;
    semanticizer = sem;
    overlayEnricher = OverlayEnricher(semanticizer: sem);
    inputEnricher = InputEnricher(runtime: rt, inspector: insp);
    toggleEnricher = ToggleEnricher(runtime: rt);
    flagEnricher = SemanticsFlagEnricher(runtime: rt);
    tabEnricher = TabLabelEnricher(runtime: rt);
    buttonEnricher = ButtonFactsEnricher(runtime: rt);
    opaqueEnricher = OpaqueWidgetEnricher(runtime: rt);
    inertEnricher = InertEnricher(runtime: rt);
    imageEnricher = ImageEnricher(runtime: rt);
    mapEnricher = MapEnricher(runtime: rt);
    iconEnricher = IconEnricher(runtime: rt);
    linkEnricher = LinkEnricher(runtime: rt);
    navEnricher = NavigationEnricher(runtime: rt);
    pagedEnricher = PagedViewportEnricher(resolver: res);
    readinessGate = ReadinessGate(reader: rd, resolver: res);
    settleDetector = SettleDetector(runtime: rt, reader: rd, notResumed: notResumed);
    final dev = device;
    nativeReader = switch (dev) {
      IosSimulator() when (dev.runner ?? nativeRunner) != null =>
        _runnerReader((dev.runner ?? nativeRunner)!, dev, null),
      IosSimulator() => NativeSceneReader(udid: dev.udid, bridgePath: dev.bridgePath),
      IosDevice() => _ocrReader(dev),
      AndroidDevice() => AndroidNativeReader(
          serial: dev.serial,
          adbPath: dev.adbPath,
          devicePixelRatio: () => dev.devicePixelRatio,
          serverCall: _serverCall(dev.server),
        ),
    };
    _wireCoveredBySystem();

    try {
      await appLogs.subscribe(rt);
    } on Object {
      // best-effort — app logs stay empty, everything else works
    }

    await _structuredErrorSub?.cancel();
    _structuredErrorSub = rt is VmServiceRuntime
        ? rt.extensionEvents
            .where((e) => e.extensionKind == structuredErrorKind)
            .listen((e) => errors.addStructured(e.extensionData?.data))
        : null;

    await _disconnectSub?.cancel();
    _disconnectSub = rt.onDisconnect.listen((_) => _dropping = _connectionDropped(runtimeFactory));

    await _isolateExitSub?.cancel();
    _agentIsolate = rt is VmServiceRuntime ? rt.selectedIsolateId : null;
    _errorRunIsolate = _agentIsolate;
    _isolateExitSub = rt is VmServiceRuntime
        ? rt.isolateExits.where((id) => id == _agentIsolate).listen((_) => unawaited(_reinstallAgent(rt)))
        : null;

    await _agentErrorSub?.cancel();
    _agentErrorSub = AppAgent.of(rt)?.errors.listen(errors.addAgentEvent);

    _lifecyclePollTimer?.cancel();
    final pushed = await _subscribeLifecycle(rt);
    final polled = nativeReader is RunnerNativeReader ||
        (!pushed && (nativeReader is NativeSceneReader || nativeReader is OcrNativeReader));
    if (polled) _startLifecyclePoll();
  }

  void _startLifecyclePoll() {
    _lifecyclePollTimer?.cancel();
    _lifecyclePollTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pollLifecycle(background: true),
    );
  }

  void _wireCoveredBySystem() {
    if (backend case final FlutterInputBackend routed) {
      final reader = nativeReader;
      routed.coveredBySystem = switch (reader) {
        AndroidNativeReader() => ({bool fresh = false}) => _foreignWindowUp(reader),
        RunnerNativeReader() => ({bool fresh = false}) => _systemSurfaceUp(reader, fresh: fresh),
        null => null,
        _ => ({bool fresh = false}) => fresh || _knownCovered ? _coveredAfterRecheck() : Future.value(false),
      };
    }
  }

  RunnerNativeReader _runnerReader(XcTestRunner runner, IosSimulator dev, double? pixelsPerPoint) {
    Future<Map<String, Object?>> tree(String? id) =>
        runner.call('GET', '/tree${id == null ? '' : '?app=${Uri.encodeQueryComponent(id)}'}',
            timeout: const Duration(seconds: 5));
    if (deviceMode) {
      return RunnerNativeReader(
        tree: tree,
        bundleId: () => bundleId,
        frontmost: () async =>
            runner.frontmost([...await const SimControl().runningApps(dev.udid), 'com.apple.springboard']),
        pixelsPerPoint: pixelsPerPoint ?? 1,
      );
    }
    return RunnerNativeReader(
      tree: tree,
      bundleId: () => bundleId,
      fallback: NativeSceneReader(udid: dev.udid, bridgePath: dev.bridgePath),
      frontWhenHidden: () async =>
          runner.frontmost([...await const SimControl().runningApps(dev.udid), 'com.apple.springboard']),
    );
  }

  /// A runner started for reads only (input stays on the configured backend); null until it is up, or when switched off.
  XcTestRunner? nativeRunner;

  /// Why native reads still use the bridge's reader: the runner is starting, or why it failed; null when it is in use or off.
  String? nativeRunnerNote;

  /// Reads native UI through [runner] from now on; in device mode [pixelsPerPoint] maps its points to screenshot pixels.
  void adoptNativeRunner(XcTestRunner runner, {double? pixelsPerPoint}) {
    final dev = device;
    if (_disposed || dev is! IosSimulator || dev.runner != null) return;
    nativeRunner = runner;
    nativeRunnerNote = null;
    nativeReader = _runnerReader(runner, dev, pixelsPerPoint);
    _wireCoveredBySystem();
    if (!deviceMode && runtime != null && !(_lifecyclePollTimer?.isActive ?? false)) _startLifecyclePoll();
  }

  /// Back to the bridge's reader, for a runner switched off after an earlier attach.
  void dropNativeRunner() {
    nativeRunnerNote = null;
    final dev = device;
    if (nativeRunner == null || dev is! IosSimulator || dev.runner != null) return;
    nativeRunner = null;
    nativeSurfaceName = null;
    nativeReader = deviceMode ? null : NativeSceneReader(udid: dev.udid, bridgePath: dev.bridgePath);
    _wireCoveredBySystem();
  }

  /// Installs glint's in-app agent and follows the lifecycle changes it posts; false when the app cannot host it, so the caller polls instead.
  Future<bool> _subscribeLifecycle(FlutterRuntime rt) async {
    final agent = AppAgent.of(rt);
    if (agent == null) return false;
    await _lifecycleSub?.cancel();
    _lifecycleSub = agent.lifecycle.listen(_applyAgentLifecycle);
    return _readAgentLifecycle(agent);
  }

  void _applyAgentLifecycle(String state) {
    if (nativeReader != null && nativeSurfaceName == null) {
      sceneMode = state == 'resumed' ? SceneMode.flutter : SceneMode.native;
    }
    _onLifecycle(state);
  }

  Future<bool> _readAgentLifecycle(AppAgent agent) async {
    try {
      final now = await agent.call(const {'op': 'lifecycle'}).timeout(lifecycleProbeTimeout);
      _applyAgentLifecycle('${now['state']}');
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _connectionDropped(FlutterRuntime Function() runtimeFactory) async {
    if (_disposed) return;
    final droppedAt = DateTime.now();
    droppedOnPurpose = exitExpected;
    _raise(AppAlert(AlertKind.disconnected, 'disconnected', '$label lost its VM service connection', {
      'reconnecting': true,
    }));
    final first = await _processVerdict();
    if (_disposed) return;
    if (first.running == false) {
      pendingEnd = first.reason ?? 'the process exited';
      await _teardownRuntime();
      await _announceTermination(first, droppedAt);
      return;
    }
    if (await _reconnect(runtimeFactory)) {
      _raise(AppAlert(AlertKind.disconnected, 'reconnected', '$label reconnected', {
        'downMs': DateTime.now().difference(droppedAt).inMilliseconds,
      }));
      return;
    }
    if (_disposed) return;
    final last = await _processVerdict();
    if (last.running == true) {
      _raise(AppAlert(
          AlertKind.disconnected, 'disconnected', '$label is still running but its VM service is unreachable', {
        'reconnecting': false,
        'processRunning': true,
      }));
      return;
    }
    await _announceTermination(last, droppedAt);
  }

  void _noteEnd(String reason) {
    if (!droppedOnPurpose) endedReason = reason;
  }

  Future<AppProcessVerdict> _processVerdict() {
    final dev = device;
    final reader = nativeReader;
    final appId =
        dev is AndroidDevice ? (bundleId ?? (reader is AndroidNativeReader ? reader.appPackage : null)) : bundleId;
    return const AppProcessProbe().check(device, appId: appId, since: attachedAt, pid: _processId);
  }

  Future<void> _announceTermination(AppProcessVerdict verdict, DateTime droppedAt) async {
    if (_terminationAnnounced || _disposed || droppedOnPurpose) return;
    _terminationAnnounced = true;
    final confirmed = verdict.running == false;
    NativeCrash? crash;
    if (confirmed) {
      await Future<void>.delayed(const Duration(seconds: 2));
      try {
        final since = droppedAt.subtract(const Duration(seconds: 30));
        crash = (await nativeCrashes()).where((c) => !c.time.isBefore(since)).firstOrNull;
      } on Object {
        crash = null;
      }
    }
    final reason = crash != null
        ? 'crashed: ${crash.line}'
        : confirmed
            ? (verdict.reason ?? 'the process exited')
            : 'the VM service connection was lost and could not be restored${verdict.reason == null ? '' : ' (${verdict.reason})'}';
    _noteEnd(reason);
    _raise(AppAlert(AlertKind.terminated, 'terminated', '$label terminated: $reason; attach again to resume watching', {
      'reason': reason,
      'confirmed': confirmed,
      if (verdict.exitStatus != null) 'exitStatus': verdict.exitStatus,
      if (crash != null) 'crash': crash.toJson(),
    }));
  }

  Future<bool> _reconnect(FlutterRuntime Function() runtimeFactory) async {
    for (var attempt = 1; attempt <= 3 && !_disposed; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        await _teardownRuntime();
        await _bind(runtimeFactory);
        reconnectCount++;
        endedReason = null;
        pendingEnd = null;
        droppedOnPurpose = false;
        news.endTold = false;
        await breakpoints.reconcile();
        _terminationAnnounced = false;
        return true;
      } on Object {
        // keep retrying until exhausted
      }
    }
    // All retries failed — the next tool call surfaces connectionLost.
    return false;
  }

  Future<void> _teardownRuntime() async {
    _lifecyclePollTimer?.cancel();
    _lifecyclePollTimer = null;
    await _lifecycleSub?.cancel();
    _lifecycleSub = null;
    await _disconnectSub?.cancel();
    _disconnectSub = null;
    await _structuredErrorSub?.cancel();
    _structuredErrorSub = null;
    await _isolateExitSub?.cancel();
    _isolateExitSub = null;
    await _agentErrorSub?.cancel();
    _agentErrorSub = null;
    await appLogs.unsubscribe();
    final rt = runtime;
    runtime = null;
    if (rt != null) {
      try {
        await rt.disconnect();
      } on Object {
        // already gone
      }
    }
  }

  /// Shows or hides a dot for each touch inside the app; never throws.
  Future<TouchesOutcome> setShowTouches(bool on) async {
    showTouches = on;
    final system = await _setSystemTouches(on);
    final rt = runtime;
    final agent = rt == null || deviceMode ? null : AppAgent.of(rt);
    if (agent == null && system.on) return const TouchesOutcome(true, system: true);
    if (agent == null) {
      return TouchesOutcome(false,
          errorKind: GlintErrorKind.flutterModeRequired,
          detail: 'touches are drawn inside the Flutter app, and $label is in device mode with no Flutter VM',
          nextSteps: const ['attach to the running Flutter app (without mode:"device") to show touches']);
    }
    try {
      final reply = await agent.setTouches(on, ownOnly: system.on);
      if (reply['on'] == on) return TouchesOutcome(on, system: system.on, systemDetail: system.why);
      return TouchesOutcome(false,
          errorKind: GlintErrorKind.unsupportedBackendAction,
          detail: reply['reason'] == 'notDebug'
              ? 'the app runs without asserts (not a debug build), and Flutter only draws debug overlays in debug builds'
              : 'the in-app agent answered ${reply['reason'] ?? reply}',
          nextSteps: const ['run the app in debug mode (flutter run), then attach again']);
    } on RuntimeConnectionLostError catch (e) {
      return TouchesOutcome(false,
          errorKind: GlintErrorKind.connectionLost,
          detail: '$e',
          nextSteps: const ['relaunch the app, then `attach` again']);
    } on RuntimeUnresponsiveError catch (e) {
      return TouchesOutcome(false,
          errorKind: GlintErrorKind.appUnresponsive,
          detail: '$e',
          nextSteps: const ['if a debugger paused the app, resume it; then set showTouches again']);
    } on Object catch (e) {
      return TouchesOutcome(false,
          errorKind: GlintErrorKind.backendToolError,
          detail: '$e',
          nextSteps: const ['set showTouches again; if it keeps failing, `report_issue` with the user\'s OK']);
    }
  }

  EmulatorTouches? _emulatorTouches;

  /// Has the device draw every real touch where glint can (an Android emulator's `show_touches`, with input through its own touchscreen); `why` says why not when [on].
  Future<({bool on, String? why})> _setSystemTouches(bool on) async {
    final dev = device;
    final b = backend;
    final adb = b is FlutterInputBackend ? b.native : b;
    if (dev is! AndroidDevice || adb is! AdbBackend) {
      return (on: false, why: on ? 'this device draws no touches of its own for glint' : null);
    }
    final setting = ShowTouchesSetting(adbPath: dev.adbPath, serial: dev.serial);
    if (!on) {
      adb.systemTouches = null;
      final t = _emulatorTouches;
      _emulatorTouches = null;
      try {
        await t?.close();
        await setting.restore();
      } on Object catch (e) {
        return (on: false, why: 'could not put Android\'s show_touches setting back: $e');
      }
      return (on: false, why: null);
    }
    if (!dev.serial.startsWith('emulator-')) {
      return (on: false, why: 'Android draws only touches from a phone\'s own screen, and glint injects them');
    }
    final emulator = await EmulatorInstance.locate(dev.serial, adbPath: dev.adbPath);
    final grpc = emulator?.grpc;
    if (grpc == null) {
      return (on: false, why: emulator?.noControlReason ?? '${dev.serial} serves no gRPC control for its touchscreen');
    }
    try {
      await setting.enable();
    } on Object catch (e) {
      return (on: false, why: 'could not switch Android\'s show_touches setting on: $e');
    }
    final t = EmulatorTouches(EmulatorControl(grpc));
    _emulatorTouches = t;
    adb.systemTouches = t;
    return (on: true, why: null);
  }

  /// Puts back an Android `show_touches` setting a glint that exited without detaching left on.
  Future<void> _restoreStaleSystemTouches() async {
    final dev = device;
    if (showTouches || dev is! AndroidDevice) return;
    final setting = ShowTouchesSetting(adbPath: dev.adbPath, serial: dev.serial);
    if (!setting.pending) return;
    try {
      await setting.restore();
    } on Object {
      // best-effort; the next attach tries again
    }
  }

  Future<void> dispose() async {
    await breakpoints.dispose();
    _disposed = true;
    if (showTouches) await _setSystemTouches(false);
    final rt = runtime;
    if (showTouches && rt != null && rt.isAttached) {
      try {
        await AppAgent.of(rt)?.setTouches(false).timeout(const Duration(seconds: 2));
      } on Object {
        // best-effort; the app may already be gone
      }
    }
    final rec = activeRecording;
    activeRecording = null;
    if (rec != null) {
      try {
        await rec.stop();
      } on Object {
        // best-effort; the recorder process is killed with our children anyway
      }
    }
    await _teardownRuntime();
    httpFailures.dispose();
    await _errorAlerts?.cancel();
    await _cameraLogs?.cancel();
    errors.dispose();
    await _alerts.close();
    await backend.close();
    captures.clear();
  }

  /// Screenshot this device into the ring. Null on failure; never throws, and nothing is recorded when [cancelled] is true once the shot is taken.
  Future<Capture?> captureNow(String trigger, {bool Function()? cancelled}) async {
    if (_disposed) return null;
    final dir = Directory('${Directory.systemTemp.path}/glint-captures/$id');
    final path = '${dir.path}/${DateTime.now().millisecondsSinceEpoch}.png';
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final shot = await CallProgress.during('taking a screenshot', () => backend.screenshot(path), key: 'screenshot');
      if (shot.error != null || shot.path == null) return null;
      if (cancelled?.call() ?? false) return null;
      final c = Capture(
        path: shot.path!,
        takenAt: DateTime.now(),
        trigger: trigger,
        lifecycle: lastLifecycle,
        width: shot.width,
        height: shot.height,
      );
      captures.add(c);
      return c;
    } on Object {
      return null;
    }
  }

  /// A lifecycle transition away from resumed (or between non-resumed states)
  /// schedules one capture after [captureSettleMs]. Fire-and-forget.
  void _onLifecycle(String? state) {
    final previous = lastLifecycle;
    lastLifecycle = state;
    final leftResumed = state != null && state != 'resumed' && state != previous;
    if (!leftResumed) return;
    Future<void>.delayed(Duration(milliseconds: captureSettleMs), () async {
      if (_disposed || lastLifecycle != state) return;
      await captureNow('lifecycle');
    });
  }

  /// Whether the last lifecycle or scene read showed the app covered or not resumed; a hint that is checked again before input is routed on it.
  bool get _knownCovered => sceneMode == SceneMode.native || (lastLifecycle != null && lastLifecycle != 'resumed');

  /// Asks the app for its lifecycle again: an answer settles it, and silence from an app last seen not resumed confirms it is suspended; the earlier reading alone never routes input.
  Future<bool> _coveredAfterRecheck() async {
    final rt = runtime;
    final agent = rt == null ? null : AppAgent.of(rt);
    if (agent == null) return false;
    try {
      final now = await agent.call(const {'op': 'lifecycle'}).timeout(coveredProbeTimeout);
      final state = '${now['state']}';
      _applyAgentLifecycle(state);
      return state != 'resumed';
    } on Object catch (e) {
      final silent = e is TimeoutException || e is RuntimeUnresponsiveError;
      return silent && _knownCovered;
    }
  }

  /// Whether a window other than the app's has focus; false when it cannot tell, so the check never blocks input.
  Future<bool> _foreignWindowUp(AndroidNativeReader reader) async {
    if (reader.appPackage == null && bundleId != null) reader.appPackage = bundleId;
    try {
      return await reader.foreignSurface() != null;
    } on Object {
      return false;
    }
  }

  /// Whether the runner sees a system surface over the app, or the app itself in the background; the free poll answer rules out a cover, and only a cover it saw, an app that left `resumed` (or a [fresh] ask after the app went quiet) costs a runner read.
  Future<bool> _systemSurfaceUp(RunnerNativeReader reader, {required bool fresh}) async {
    final left = lastLifecycle != null && lastLifecycle != 'resumed';
    if (!fresh && nativeSurfaceName == null && !left) return false;
    try {
      nativeSurfaceName = await reader.foreignSurface();
      return nativeSurfaceName != null || reader.appBackgrounded;
    } on Object {
      return false;
    }
  }

  /// How long a native surface read may take before it counts as unreadable.
  static const surfaceReadTimeout = Duration(seconds: 5);

  /// The native surface over the app as data, reusing [shot] when the reader works from screenshots; null when it cannot be read in [surfaceReadTimeout] or says nothing.
  Future<NativeSurface?> readNativeSurface({String? shot}) async {
    final reader = nativeReader;
    if (reader == null) return null;
    try {
      final scene = reader is OcrNativeReader
          ? await _readOcrSurface(reader, shot)
          : await reader.readSnapshot().timeout(surfaceReadTimeout);
      if (scene.root.glintId == '_native_surface') return null;
      final surface = classifySurface(scene, owner: nativeSurfaceName);
      cameraHint.see([if (surface.title != null) surface.title!, ...surface.texts]);
      return surface.hasContent || surface.owner != null ? surface : null;
    } on Object {
      return null;
    }
  }

  /// Reads an iPhone surface, stopping the recognition it started when the read outlives its budget.
  Future<Scene> _readOcrSurface(OcrNativeReader reader, String? shot) async {
    final path = shot ?? await reader.capture().timeout(surfaceReadTimeout);
    if (path == null) return reader.readSnapshot().timeout(surfaceReadTimeout);
    return CallProgress.timeboxed(surfaceReadTimeout, () => reader.readFrom(path));
  }

  /// The lifecycle when the app is not resumed, so a read that waits on frames cannot finish; null when it is resumed or unknown.
  Future<String?> notResumed() async {
    final cached = lastLifecycle;
    final rt = runtime;
    if (cached == null || cached == 'resumed' || rt == null) return null;
    try {
      final live =
          await rt.evaluateString('WidgetsBinding.instance.lifecycleState?.name ?? ""').timeout(lifecycleProbeTimeout);
      if (live == 'resumed') {
        _onLifecycle(live);
        return null;
      }
      return live == null || live.isEmpty ? cached : live;
    } on Object {
      return cached;
    }
  }

  /// Re-read the lifecycle now instead of waiting for the next poll tick, so a
  /// read right after a native dialog closes does not report a stale mode.
  Future<void> refreshSceneMode() async {
    if (deviceMode) {
      nativeSurfaceName = await nativeReader?.foreignSurface();
      return;
    }
    await _pollLifecycle();
  }

  /// A suspended app (device locked, backgrounded) never answers; a live one answers well inside this.
  static const lifecycleProbeTimeout = Duration(seconds: 2);

  /// The agent's lifecycle answer needs no compile, so before routing input on a covered app it gets this long; silence counts as covered, and a wrong guess only sends the touch through the device.
  static const coveredProbeTimeout = Duration(milliseconds: 700);

  int _backgroundTicks = 0;

  /// A [background] tick reads the runner's tree (about 90 ms) only every fourth time; actions and `get_scene` always do.
  Future<void> _pollLifecycle({bool background = false}) async {
    final rt = runtime;
    final native = nativeReader;
    if (rt == null || native == null) return;
    if (native is AndroidNativeReader && native.appPackage == null && bundleId != null) {
      native.appPackage = bundleId;
    }
    if (native is AndroidNativeReader && native.appPackage == null) {
      try {
        final s = await rt
            .evaluateString('WidgetsBinding.instance.lifecycleState?.name ?? ""')
            .timeout(lifecycleProbeTimeout);
        if (s == 'resumed') await native.learnAppPackage();
      } on Object {
        // not learnable yet; the next poll tries again
      }
    }
    final skipForeign = background && native is RunnerNativeReader && _backgroundTicks++ % 4 != 0;
    final foreign = skipForeign ? nativeSurfaceName : await native.foreignSurface();
    nativeSurfaceName = foreign;
    if (foreign != null) {
      sceneMode = SceneMode.native;
      return;
    }
    try {
      final state = await rt
          .evaluateString('WidgetsBinding.instance.lifecycleState?.name ?? "unknown"', rethrowErrors: true)
          .timeout(lifecycleProbeTimeout);
      _lifecycleChecked();
      _pausedCheckedAt = null;
      sceneMode = (state == null || state == 'resumed') ? SceneMode.flutter : SceneMode.native;
      _onLifecycle(state ?? 'resumed');
    } on RuntimeConnectionLostError {
      return;
    } on TimeoutException catch (e) {
      if (!await _markPausedIfShown(native)) _lifecycleCheckFailed(e, silent: true);
    } on RuntimeUnresponsiveError catch (e) {
      if (!await _markPausedIfShown(native)) _lifecycleCheckFailed(e, silent: true);
    } on Object catch (e) {
      if (!await _markPausedIfShown(native)) _lifecycleCheckFailed(e, silent: false);
    }
  }

  /// Slow is not suspended (the first eval also resolves the eval library); only a locked device or a backgrounded app settles it.
  Future<bool> _markPausedIfShown(NativeReader native) async {
    if (!await _pausedShown(native)) return false;
    _lifecycleChecked();
    sceneMode = SceneMode.native;
    _onLifecycle('paused');
    return true;
  }

  /// Longest a verdict on "is the app shown paused" is reused before the runner and the device are asked again.
  static const pausedEvidenceInterval = Duration(seconds: 2);

  DateTime? _pausedCheckedAt;
  bool _pausedEvidence = false;

  Future<bool> _pausedShown(NativeReader native) async {
    final checked = _pausedCheckedAt;
    if (checked != null && DateTime.now().difference(checked) < pausedEvidenceInterval) return _pausedEvidence;
    _pausedCheckedAt = DateTime.now();
    return _pausedEvidence = await _readPausedEvidence(native);
  }

  Future<bool> _readPausedEvidence(NativeReader native) async {
    if (native is RunnerNativeReader) {
      await native.foreignSurface();
      if (native.appBackgrounded) return true;
    }
    try {
      return await backend.lockState() == true;
    } on Object {
      return false;
    }
  }

  /// Consecutive lifecycle checks that failed with nothing showing the app is paused.
  int _lifecycleFailures = 0;
  DateTime? _lifecycleFailingSince;
  String? _lifecycleFailure;
  bool _lifecycleFailureSilent = false;
  bool _lifecycleFailureReported = false;

  /// Failed checks in a row before the agent is told the lifecycle may be stale.
  static const lifecycleFailureLimit = 3;

  void _lifecycleChecked() {
    _lifecycleFailures = 0;
    _lifecycleFailingSince = null;
    _lifecycleFailure = null;
    _lifecycleFailureSilent = false;
    _lifecycleFailureReported = false;
  }

  void _lifecycleCheckFailed(Object error, {required bool silent}) {
    _lifecycleFailures++;
    _lifecycleFailingSince ??= DateTime.now();
    _lifecycleFailureSilent = silent;
    final line = _failureCause(error).split('\n').first;
    _lifecycleFailure = line.length > 160 ? '${line.substring(0, 160)}...' : line;
  }

  static String _failureCause(Object error) {
    if (error is RuntimeEvalError) return error.message;
    final text = '$error';
    final type = '${error.runtimeType}';
    return text.startsWith(type) ? text : '$type: $text';
  }

  /// The one-time warning for a streak of unexplained lifecycle check failures; null when there is none to report.
  String? takeLifecycleWarning() {
    if (_lifecycleFailures < lifecycleFailureLimit || _lifecycleFailureReported) return null;
    _lifecycleFailureReported = true;
    if (!_lifecycleFailureSilent) return 'lifecycle checks are failing: $_lifecycleFailure; get_scene may be stale';
    final seconds = DateTime.now().difference(_lifecycleFailingSince ?? DateTime.now()).inSeconds;
    return 'the app has not answered lifecycle checks for $seconds s; get_scene may be stale';
  }

  Future<void> _reinstallAgent(VmServiceRuntime rt) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (_disposed || !identical(runtime, rt)) return;
    try {
      await rt.isolateReady();
      await followRestartedIsolate();
      _agentIsolate = rt.selectedIsolateId;
    } on Object {
      return;
    }
  }

  /// Installs the in-app agent in a restarted app's new isolate and reads its lifecycle; polls instead when that fails.
  Future<void> followRestartedIsolate() async {
    final rt = runtime;
    if (rt == null || deviceMode || _disposed) return;
    final isolate = rt is VmServiceRuntime ? rt.selectedIsolateId : null;
    if (isolate != null && isolate != _errorRunIsolate) {
      _errorRunIsolate = isolate;
      errors.startRun();
    }
    final agent = AppAgent.of(rt);
    if (agent != null && await _readAgentLifecycle(agent)) return;
    final reader = nativeReader;
    final polled = reader is RunnerNativeReader || reader is NativeSceneReader || reader is OcrNativeReader;
    if (polled && !(_lifecyclePollTimer?.isActive ?? false)) _startLifecyclePoll();
  }
}

/// A call into [server] for the native reader, null when there is no server or it failed.
Future<Map<String, Object?>?> Function(Map<String, Object?>)? _serverCall(AndroidServer? server) {
  if (server == null) return null;
  return (request) async {
    if (!server.running) return null;
    try {
      return await server.call(request);
    } on AndroidServerError {
      return null;
    }
  };
}
