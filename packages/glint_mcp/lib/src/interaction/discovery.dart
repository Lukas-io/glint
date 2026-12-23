import 'dart:convert';
import 'dart:io';

import 'device.dart';
import 'launcher.dart' show flutterAppProblem;
import 'bounded_process.dart';
import 'process_state.dart';

/// A simulator / emulator that is currently booted and drivable.
class BootedDevice {
  const BootedDevice({
    required this.platform,
    required this.id,
    required this.name,
    this.osVersion,
    this.physical = false,
    this.idle = false,
  });

  /// ios → simulator UDID; android → adb serial.
  final DevicePlatform platform;
  final String id;
  final String name;

  /// e.g. "iOS 26.5". Null when unknown.
  final String? osVersion;

  /// A real phone rather than a simulator or emulator.
  final bool physical;

  /// A paired phone whose tunnel to this Mac is closed until something wakes it.
  final bool idle;

  Map<String, Object?> toJson() => {
        'platform': platform.name,
        'id': id,
        'name': name,
        if (osVersion != null) 'osVersion': osVersion,
        if (physical) 'physical': true,
        if (idle) 'needsWake': true,
      };
}

/// The device an app runs on, recovered from a VM service port, plus iOS bundle identity from Info.plist.
class AppDeviceLink {
  const AppDeviceLink({
    required this.deviceId,
    this.appName,
    this.bundleId,
    this.displayName,
  });

  /// iOS simulator UDID or Android serial that hosts the app on this port.
  final String deviceId;

  /// `.app` bundle folder name (iOS) — usually the generic "Runner".
  final String? appName;

  /// CFBundleIdentifier, e.g. `com.example.acmepay`.
  final String? bundleId;

  /// CFBundleDisplayName / CFBundleName, e.g. `Acme Pay`.
  final String? displayName;
}

/// One running Flutter app, correlated to its device and identity as far as
/// the host can tell without connecting to the VM.
class RunningApp {
  const RunningApp({
    required this.vmUri,
    this.platform,
    this.deviceId,
    this.deviceName,
    this.bundleId,
    this.displayName,
    this.appName,
  });

  final Uri vmUri;
  final DevicePlatform? platform;
  final String? deviceId;
  final String? deviceName;
  final String? bundleId;
  final String? displayName;
  final String? appName;

  /// Best human label; null when nothing but the URI is known.
  String? get label => displayName ?? bundleId ?? appName;

  /// Case-insensitive match on app identity or device (id or name prefix).
  bool matches(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return false;
    if (deviceId?.toLowerCase() == q) return true;
    for (final s in [displayName, bundleId, appName, deviceName]) {
      if (s == null) continue;
      final v = s.toLowerCase();
      if (v == q || v.startsWith(q)) return true;
    }
    return false;
  }

  Map<String, Object?> toJson() => {
        'vmUri': vmUri.toString(),
        if (platform != null) 'platform': platform!.name,
        if (deviceId != null) 'device': deviceId,
        if (deviceName != null) 'deviceName': deviceName,
        if (label != null) 'app': label,
        if (bundleId != null) 'bundleId': bundleId,
      };
}

/// Running Flutter VM URIs + booted devices. Uncorrelated by design — a 127.0.0.1 URI carries no device identity; `attach` pairs them later.
class DiscoveryResult {
  const DiscoveryResult({required this.vmUris, required this.devices, this.phones = const []});

  final List<Uri> vmUris;
  final List<BootedDevice> devices;

  /// Every physical iPhone `devicectl` knows, usable or not.
  final List<KnownPhone> phones;

  List<BootedDevice> devicesFor(DevicePlatform p) => devices.where((d) => d.platform == p).toList();

  /// [devices] and the idle phones, which are offered but never picked for the agent.
  List<BootedDevice> get choices => [
        ...devices,
        for (final p in phones)
          if (p.idle) p.toDevice()
      ];

  String? phoneOsVersion(String udid) => phones.where((p) => p.udid == udid).firstOrNull?.osVersion;

  /// The UDID of the phone [query] names by UDID, CoreDevice identifier or device name, unless a booted device has that id.
  String? phoneUdid(String? query) {
    if (query == null || devices.any((d) => !d.physical && d.id == query)) return null;
    final hits = phones.where((p) => p.isNamed(query)).toList();
    return hits.length == 1 ? hits.single.udid : null;
  }
}

/// Where `adb` lives: [explicit] first, then PATH, then the usual SDK homes
/// (`ANDROID_HOME`, `ANDROID_SDK_ROOT`, `~/Library/Android/sdk`,
/// `~/Android/Sdk`). Null when none exists — callers say so instead of
/// reporting "no android device".
String? resolveAdbPath(String? explicit, [Map<String, String>? env]) {
  final e = env ?? Platform.environment;
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final exe = Platform.isWindows ? 'adb.exe' : 'adb';
  final sep = Platform.isWindows ? ';' : ':';
  for (final dir in (e['PATH'] ?? '').split(sep)) {
    if (dir.isEmpty) continue;
    final f = File('$dir/$exe');
    if (f.existsSync()) return f.path;
  }
  final home = e['HOME'] ?? e['USERPROFILE'] ?? '';
  final roots = [
    e['ANDROID_HOME'],
    e['ANDROID_SDK_ROOT'],
    if (home.isNotEmpty) '$home/Library/Android/sdk',
    if (home.isNotEmpty) '$home/Android/Sdk',
    if (e['LOCALAPPDATA'] != null) '${e['LOCALAPPDATA']}/Android/Sdk',
  ];
  for (final root in roots) {
    if (root == null || root.isEmpty) continue;
    final f = File('$root/platform-tools/$exe');
    if (f.existsSync()) return f.path;
  }
  return null;
}

/// Finds running Flutter apps + booted devices so `attach` can auto-fill omitted args.
/// Pure host inspection: `ps` for VM URIs, `xcrun simctl` for iOS sims, `adb devices` for Android.
class DeviceDiscovery {
  const DeviceDiscovery({this.adbPath = 'adb'});

  final String adbPath;

  /// Whether [deviceId] is still booted / connected — the cheap check behind
  /// `deviceGone`, so a closed simulator is named instead of guessed at.
  /// The package in front on Android device [serial] (e.g. the launcher), or null when adb cannot tell.
  Future<String?> foregroundPackage(String serial) async {
    try {
      final res = await runBounded(adbPath, ['-s', serial, 'shell', 'dumpsys', 'activity', 'activities'],
          timeout: const Duration(seconds: 3), phase: 'adb dumpsys activity');
      final m = RegExp(r'topResumedActivity=ActivityRecord\{\S+ \S+ ([\w.]+)/').firstMatch(res.stdout as String);
      return m?.group(1);
    } on Object {
      return null;
    }
  }

  /// The Android package whose process is [pid] on [serial], or null when adb cannot tell.
  Future<String?> androidPackageForPid(String serial, int pid) async {
    try {
      final res = await runBounded(adbPath, ['-s', serial, 'shell', 'cat', '/proc/$pid/cmdline'],
          timeout: const Duration(seconds: 3), phase: 'adb cmdline');
      final name = (res.stdout as String).replaceAll('\u0000', '').trim().split(':').first;
      return RegExp(r'^[A-Za-z][\w]*(\.\w+)+$').hasMatch(name) ? name : null;
    } on Object {
      return null;
    }
  }

  Future<bool> isDevicePresent(String deviceId, DevicePlatform platform) async {
    final devices = platform == DevicePlatform.ios
        ? [
            ...await _bootedIosSims(),
            if (isPhysicalIosUdid(deviceId))
              for (final p in await _iPhones())
                if (p.connected || p.idle) p.toDevice()
          ]
        : await _adbDevices();
    return devices.any((d) => d.id == deviceId);
  }

  /// Why each of [devices] is gone from the host, keyed by id; one `adb devices` and one `simctl list` at most, run together. A device the host could not be asked about, and a physical iPhone, is left out.
  Future<Map<String, String>> goneReasons(Iterable<({String id, DevicePlatform platform})> devices) async {
    final android = [
      for (final d in devices)
        if (d.platform == DevicePlatform.android) d.id
    ];
    final sims = [
      for (final d in devices)
        if (d.platform == DevicePlatform.ios && !isPhysicalIosUdid(d.id)) d.id
    ];
    final states = await Future.wait([
      android.isEmpty ? Future.value(null) : _adbStates(),
      sims.isEmpty ? Future.value(null) : _simStates(),
    ]);
    final adb = states[0];
    final simctl = states[1];
    return {
      if (adb != null)
        for (final id in android)
          if (adb[id] != 'device')
            id: adb[id] == null ? 'not listed by `adb devices`' : '`adb devices` lists it as ${adb[id]}',
      if (simctl != null)
        for (final id in sims)
          if (simctl[id] != 'Booted') id: simctl[id] == null ? 'not listed by `simctl`' : 'simulator is ${simctl[id]}',
    };
  }

  /// Serial to adb state from `adb devices`, or null when adb did not answer.
  Future<Map<String, String>?> _adbStates() async {
    try {
      final res = await runBounded(adbPath, ['devices'], timeout: const Duration(seconds: 3), phase: 'adb devices');
      if (res.exitCode != 0) return null;
      final out = <String, String>{};
      for (final line in (res.stdout as String).split('\n').skip(1)) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length >= 2) out[parts[0]] = parts[1];
      }
      return out;
    } on Object {
      return null;
    }
  }

  /// UDID to simulator state from `simctl list devices -j`, or null when simctl did not answer.
  Future<Map<String, String>?> _simStates() async {
    try {
      final res = await runBounded('xcrun', ['simctl', 'list', 'devices', '-j'],
          timeout: const Duration(seconds: 3), phase: 'simctl list devices');
      if (res.exitCode != 0) return null;
      final devices = (jsonDecode(res.stdout as String) as Map)['devices'];
      if (devices is! Map) return null;
      return {
        for (final list in devices.values.whereType<List>())
          for (final d in list.whereType<Map>())
            if (d['udid'] is String) d['udid'] as String: '${d['state']}',
      };
    } on Object {
      return null;
    }
  }

  Future<DiscoveryResult> scan() async {
    final vmUris = await _scanVmUris();
    final ios = await _bootedIosSims();
    final phones = await _iPhones();
    final android = await _adbDevices();
    return DiscoveryResult(vmUris: vmUris, phones: phones, devices: [
      ...ios,
      for (final p in phones)
        if (p.connected) p.toDevice(),
      ...android
    ]);
  }

  // ── running Flutter VM service URIs ──────────────────────────────────────
  // Matches the canonical Dart VM service URI http://127.0.0.1:PORT/TOKEN=/ ;
  // restricted to Dart/Flutter process lines so unrelated localhost URLs don't leak in.
  static final _vmUriPattern = RegExp(
    r'http://(?:127\.0\.0\.1|localhost):\d+/[A-Za-z0-9_=+\-/]*',
  );

  Future<List<Uri>> _scanVmUris() async {
    final ProcessResult res;
    try {
      res = await runBounded('ps', ['-Axww', '-o', 'args='], timeout: const Duration(seconds: 5), phase: 'ps');
    } on Object {
      return const [];
    }
    if (res.exitCode != 0) return const [];

    final seen = <String>{};
    final uris = <Uri>[];
    for (final line in (res.stdout as String).split('\n')) {
      if (!line.contains('dart') &&
          !line.contains('flutter') &&
          !line.contains('vm-service') &&
          !line.contains('development-service')) {
        continue;
      }
      for (final m in _vmUriPattern.allMatches(line)) {
        final raw = m.group(0)!;
        if (seen.add(raw)) {
          final parsed = Uri.tryParse(raw);
          if (parsed != null) uris.add(parsed);
        }
      }
    }
    return uris;
  }

  // ── booted iOS simulators ────────────────────────────────────────────────
  Future<List<KnownPhone>> _iPhones() async {
    final out = File('${Directory.systemTemp.path}/glint-devicectl-$pid.json');
    try {
      final res = await runBounded('xcrun', ['devicectl', 'list', 'devices', '-q', '-j', out.path],
          timeout: const Duration(seconds: 15), phase: 'devicectl list devices');
      if (res.exitCode != 0 || !out.existsSync()) return const [];
      return parseIPhones(out.readAsStringSync());
    } on Object {
      return const [];
    } finally {
      try {
        out.deleteSync();
      } on Object {
        // already gone
      }
    }
  }

  Future<List<BootedDevice>> _bootedIosSims() async {
    final ProcessResult res;
    try {
      res = await runBounded('xcrun', ['simctl', 'list', 'devices', 'booted', '-j'],
          timeout: const Duration(seconds: 10), phase: 'simctl list booted devices');
    } on Object {
      return const [];
    }
    if (res.exitCode != 0) return const [];

    final Object? json;
    try {
      json = jsonDecode(res.stdout as String);
    } on Object {
      return const [];
    }
    if (json is! Map) return const [];
    final devices = json['devices'];
    if (devices is! Map) return const [];

    final out = <BootedDevice>[];
    for (final entry in devices.entries) {
      final runtimeDevices = entry.value;
      if (runtimeDevices is! List) continue;
      final osVersion = _osVersionFromRuntimeKey(entry.key);
      for (final d in runtimeDevices) {
        if (d is! Map) continue;
        if (d['state'] != 'Booted') continue;
        final udid = d['udid'] as String?;
        if (udid == null) continue;
        out.add(BootedDevice(
          platform: DevicePlatform.ios,
          id: udid,
          name: (d['name'] as String?) ?? 'iOS Simulator',
          osVersion: osVersion,
        ));
      }
    }
    return out;
  }

  // "com.apple.CoreSimulator.SimRuntime.iOS-26-5" → "iOS 26.5".
  static String? _osVersionFromRuntimeKey(String key) {
    final m = RegExp(r'SimRuntime\.([A-Za-z]+)-(\d+)-(\d+)').firstMatch(key);
    if (m == null) return null;
    return '${m.group(1)} ${m.group(2)}.${m.group(3)}';
  }

  // ── app → device correlation ─────────────────────────────────────────────
  /// Recover the device an app runs on from its VM service URI — when several sims share 127.0.0.1
  /// the port is ambiguous, but the listening process reveals its sim.
  /// Describe every running app in [scan]: device (iOS via the flutter_tools
  /// process chain, Android via `adb forward`) plus bundle identity when the
  /// app's Info.plist is reachable. Best-effort per app; never throws.
  Future<List<RunningApp>> describeRunningApps(DiscoveryResult scan) async {
    final out = <RunningApp>[];
    for (final uri in scan.vmUris) {
      AppDeviceLink? link;
      DevicePlatform? platform;
      try {
        link = await _correlateIosSim(uri.port, scan.devices);
        if (link != null) platform = DevicePlatform.ios;
        if (link == null && scan.devicesFor(DevicePlatform.android).isNotEmpty) {
          link = await _correlateAndroid(uri.port);
          if (link != null) platform = DevicePlatform.android;
        }
      } on Object {
        link = null;
      }
      var bundleId = link?.bundleId;
      var displayName = link?.displayName;
      if (link != null && platform == DevicePlatform.ios && displayName == null) {
        final info = await appInfoForDevice(link.deviceId);
        bundleId ??= info?.$1;
        displayName ??= info?.$2;
      }
      BootedDevice? dev;
      for (final d in scan.devices) {
        if (d.id == link?.deviceId) dev = d;
      }
      out.add(RunningApp(
        vmUri: uri,
        platform: platform ?? dev?.platform,
        deviceId: link?.deviceId,
        deviceName: dev?.name,
        bundleId: bundleId,
        displayName: displayName,
        appName: link?.appName,
      ));
    }
    return collapseSameApp(out);
  }

  Future<AppDeviceLink?> correlate(Uri vmUri, DevicePlatform platform) async {
    final port = vmUri.port;
    if (port == 0) return null;
    return switch (platform) {
      DevicePlatform.ios => _correlateIosSim(port, const []),
      DevicePlatform.android => _correlateAndroid(port),
    };
  }

  /// The port's listener is the `flutter run` tool process (DDS host), whose
  /// command line names the target with `-d <udid|name>`; the app path form
  /// (`CoreSimulator/Devices/<udid>/…/X.app`) is checked first where present.
  /// Walks up to three parents in case the listener is a helper child.
  Future<AppDeviceLink?> _correlateIosSim(int port, List<BootedDevice> booted) async {
    var pid = await _listeningPid(port);
    for (var hop = 0; pid != null && hop < 4; hop++) {
      final ProcessResult ps;
      try {
        ps = await runBounded('ps', ['-o', 'ppid=,command=', '-p', '$pid'],
            timeout: const Duration(seconds: 5), phase: 'ps');
      } on Object {
        return null;
      }
      if (ps.exitCode != 0) return null;
      final line = (ps.stdout as String).trim();
      final split = line.indexOf(' ');
      final ppid = int.tryParse(split < 0 ? line : line.substring(0, split));
      final cmd = split < 0 ? '' : line.substring(split + 1);
      final link = await linkFromCommandLine(cmd, booted, _readBundleInfo);
      if (link != null) return link;
      if (ppid == null || ppid <= 1) break;
      pid = ppid;
    }
    return null;
  }

  /// Pure: the device link a process command line reveals, if any.
  static Future<AppDeviceLink?> linkFromCommandLine(
    String cmd,
    List<BootedDevice> booted,
    Future<(String?, String?)?> Function(String appPath) readBundle,
  ) async {
    final pathUdid = RegExp(r'CoreSimulator/Devices/([0-9A-Fa-f-]{36})').firstMatch(cmd)?.group(1);
    if (pathUdid != null) {
      final appMatch = RegExp(r'(\S*/([^/]+)\.app)').firstMatch(cmd);
      final info = appMatch != null ? await readBundle(appMatch.group(1)!) : null;
      return AppDeviceLink(
        deviceId: pathUdid,
        appName: appMatch?.group(2),
        bundleId: info?.$1,
        displayName: info?.$2,
      );
    }
    final flag =
        RegExp(r'(?:^|\s)(?:-d|--device-id)[=\s]+("[^"]+"|\S+)').firstMatch(cmd)?.group(1)?.replaceAll('"', '');
    if (flag == null) return null;
    if (RegExp(r'^[0-9A-Fa-f-]{36}$').hasMatch(flag) || isPhysicalIosUdid(flag)) {
      return AppDeviceLink(deviceId: flag);
    }
    final q = flag.toLowerCase();
    for (final d in booted) {
      if (d.platform != DevicePlatform.ios) continue;
      final n = d.name.toLowerCase();
      if (n == q || n.startsWith(q) || d.id.toLowerCase().startsWith(q)) {
        return AppDeviceLink(deviceId: d.id);
      }
    }
    return null;
  }

  /// (CFBundleIdentifier, CFBundleDisplayName ?? CFBundleName) from an app's
  /// Info.plist, via `plutil`. Null if unreadable.
  Future<(String?, String?)?> _readBundleInfo(String appPath) async {
    try {
      final r = await runBounded('plutil', ['-convert', 'json', '-o', '-', '$appPath/Info.plist'],
          timeout: const Duration(seconds: 10), phase: 'plutil reading app info');
      if (r.exitCode != 0) return null;
      final j = jsonDecode(r.stdout as String);
      if (j is! Map) return null;
      return (
        j['CFBundleIdentifier'] as String?,
        (j['CFBundleDisplayName'] ?? j['CFBundleName']) as String?,
      );
    } on Object {
      return null;
    }
  }

  Future<AppDeviceLink?> _correlateAndroid(int port) async {
    final ProcessResult res;
    try {
      res = await runBounded(adbPath, ['forward', '--list'],
          timeout: const Duration(seconds: 5), phase: 'adb forward list');
    } on Object {
      return null;
    }
    if (res.exitCode != 0) return null;
    // Each line: "<serial> tcp:<hostPort> tcp:<devicePort>".
    for (final line in (res.stdout as String).split('\n')) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length >= 2 && parts[1] == 'tcp:$port') {
        return AppDeviceLink(deviceId: parts[0]);
      }
    }
    return null;
  }

  Future<int?> _listeningPid(int port) async => (await portOwners(port)).pids.firstOrNull;

  // ── project dir (for relaunch) ───────────────────────────────────────────
  /// Flutter project root behind a running app: the cwd of the DDS serving [vmUri] (its listener, or the DDS fronting that raw VM port) or of its `flutter run` parent, when that folder is a Flutter app.
  Future<String?> projectDirForVm(Uri vmUri) async {
    final port = vmUri.port;
    if (port == 0) return null;
    for (final start in [...(await portOwners(port)).pids, ...await _ddsPidsFronting(port)]) {
      int? pid = start;
      for (var hop = 0; pid != null && pid > 1 && hop < 3; hop++) {
        final cwd = await _cwdOf(pid);
        if (cwd != null && flutterAppProblem(cwd) == null) return cwd;
        pid = await _parentOf(pid);
      }
    }
    return null;
  }

  Future<List<int>> _ddsPidsFronting(int vmPort) async {
    final ProcessResult res;
    try {
      res = await runBounded('ps', ['-eo', 'pid=,command='], timeout: const Duration(seconds: 5), phase: 'ps');
    } on Object {
      return const [];
    }
    if (res.exitCode != 0) return const [];
    final fronting = RegExp('development-service .*--vm-service-uri=https?://[^/:]+:$vmPort/');
    return (res.stdout as String)
        .split('\n')
        .where(fronting.hasMatch)
        .map((line) => int.tryParse(line.trim().split(' ').first))
        .whereType<int>()
        .toList();
  }

  Future<int?> _parentOf(int pid) async {
    try {
      final r = await runBounded('ps', ['-o', 'ppid=', '-p', '$pid'], timeout: const Duration(seconds: 5), phase: 'ps');
      return r.exitCode == 0 ? int.tryParse((r.stdout as String).trim()) : null;
    } on Object {
      return null;
    }
  }

  Future<String?> _cwdOf(int pid) async {
    final ProcessResult res;
    try {
      res = await runBounded('lsof', ['-a', '-p', '$pid', '-d', 'cwd', '-Fn'],
          timeout: const Duration(seconds: 5), phase: 'lsof');
    } on Object {
      return null;
    }
    if (res.exitCode != 0) return null;
    for (final line in (res.stdout as String).split('\n')) {
      if (line.startsWith('n')) return line.substring(1);
    }
    return null;
  }

  // ── app identity for the CORRELATED project (precise) ────────────────────
  /// (CFBundleIdentifier, display name) from the app flutter built for
  /// [projectDir]. Tied to the exact project behind our VM ([projectDirForVm]),
  /// so it can't grab a different app that also ran on the device. Null when no
  /// built product exists (e.g. attached to an app we didn't build here).
  Future<(String?, String?)?> appInfoForProject(String projectDir) async {
    for (final variant in const ['iphonesimulator', 'iphoneos']) {
      final appDir = '$projectDir/build/ios/$variant/Runner.app';
      if (!File('$appDir/Info.plist').existsSync()) continue;
      final info = await _readBundleInfo(appDir);
      if (info != null && info.$1 != null) return info;
    }
    return null;
  }

  // ── app identity for a known device (bundle id, for kill/identity) ────────
  /// (CFBundleIdentifier, display name) of the user app running on iOS [udid],
  /// found by its `Containers/Bundle/Application/…app` process — device-global,
  /// NOT correlated to our VM. Fallback only, for when the project dir is
  /// unknown; prefer [appInfoForProject].
  ///
  /// Returns null when MORE THAN ONE distinct app is running on the sim: the
  /// scan can't tell which one owns the caller's VM, and a wrong bundleId would
  /// make kill_app terminate the wrong app. Callers fall back to the VM's
  /// authoritative package name instead of a guessed identity.
  Future<(String?, String?)?> appInfoForDevice(String udid) async {
    final ProcessResult ps;
    try {
      ps = await runBounded('ps', ['-Axww', '-o', 'command='], timeout: const Duration(seconds: 5), phase: 'ps');
    } on Object {
      return null;
    }
    if (ps.exitCode != 0) return null;
    final appPaths = flutterBundlesFirst(appBundlePathsForDevice(ps.stdout as String, udid),
        isFlutter: (p) => Directory('$p/Frameworks/Flutter.framework').existsSync());
    if (appPaths.length != 1) return null; // none, or ambiguous
    return await _readBundleInfo(appPaths.first);
  }

  /// The Flutter apps among [paths] when there are any: a VM service belongs to one, so another app on the simulator (glint's own XCTest runner host, a system helper) must not make the device ambiguous.
  static List<String> flutterBundlesFirst(List<String> paths, {required bool Function(String path) isFlutter}) {
    final flutter = paths.where(isFlutter).toList();
    return flutter.isEmpty ? paths : flutter;
  }

  /// Distinct `…app` bundle paths for [udid] found in `ps` [output]. More than
  /// one means multiple apps share the sim — the caller treats that as
  /// ambiguous. Static + pure so it's unit-testable without a live `ps`.
  static List<String> appBundlePathsForDevice(String output, String udid) {
    final re = RegExp(
      '(/\\S*/CoreSimulator/Devices/$udid/data/Containers/'
      'Bundle/Application/[^/]+/[^/]+\\.app)',
    );
    final appPaths = <String>{};
    for (final line in output.split('\n')) {
      final appPath = re.firstMatch(line)?.group(1);
      if (appPath != null) appPaths.add(appPath);
    }
    return appPaths.toList();
  }

  // ── connected Android devices / emulators ────────────────────────────────
  Future<List<BootedDevice>> _adbDevices() async {
    final ProcessResult res;
    try {
      res = await runBounded(adbPath, ['devices', '-l'], timeout: const Duration(seconds: 5), phase: 'adb devices');
    } on Object {
      return const []; // adb not installed → no Android targets
    }
    if (res.exitCode != 0) return const [];

    final out = <BootedDevice>[];
    // First line is the "List of devices attached" header.
    for (final line in (res.stdout as String).split('\n').skip(1)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.length < 2 || parts[1] != 'device') continue; // skip offline
      var name = parts[0];
      for (final p in parts.skip(2)) {
        if (p.startsWith('model:')) {
          name = p.substring('model:'.length).replaceAll('_', ' ');
        }
      }
      out.add(BootedDevice(
        platform: DevicePlatform.android,
        id: parts[0],
        name: name,
      ));
    }
    return out;
  }
}

/// Drops later entries for the same bundle on the same device: one app can surface under two URIs (its DDS and the raw VM, or a helper process quoting it).
List<RunningApp> collapseSameApp(List<RunningApp> apps) {
  final seen = <String>{};
  return [
    for (final a in apps)
      if (a.deviceId == null || a.bundleId == null || seen.add('${a.deviceId}|${a.bundleId}')) a,
  ];
}

/// A physical iPhone's UDID (`00008130-000C59A60261001C`), as opposed to a simulator's 36-character one.
bool isPhysicalIosUdid(String id) => RegExp(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}$').hasMatch(id);

/// A physical iPhone as `devicectl list devices` reports it.
class KnownPhone {
  const KnownPhone({
    required this.udid,
    required this.name,
    this.identifier,
    this.osVersion,
    this.paired = false,
    this.tunnel,
  });

  final String udid;
  final String name;

  /// CoreDevice's own id, which looks like a simulator UDID.
  final String? identifier;
  final String? osVersion;
  final bool paired;

  /// `connected`, `disconnected` (idle) or `unavailable`.
  final String? tunnel;

  bool get connected => paired && tunnel == 'connected';
  bool get idle => paired && tunnel == 'disconnected';

  bool isNamed(String query) {
    final q = query.toLowerCase();
    return udid.toLowerCase() == q || identifier?.toLowerCase() == q || name.toLowerCase() == q;
  }

  BootedDevice toDevice() => BootedDevice(
        platform: DevicePlatform.ios,
        id: udid,
        name: name,
        osVersion: osVersion,
        physical: true,
        idle: idle,
      );
}

/// The physical iOS devices in a `devicectl list devices -j` file.
List<KnownPhone> parseIPhones(String json) {
  final Object? root;
  try {
    root = jsonDecode(json);
  } on Object {
    return const [];
  }
  final result = root is Map ? root['result'] : null;
  final devices = result is Map ? result['devices'] : null;
  if (devices is! List) return const [];
  return [
    for (final d in devices.whereType<Map>())
      if ((d['hardwareProperties'] as Map?)?['reality'] != 'simulated' &&
          (d['hardwareProperties'] as Map?)?['platform'] == 'iOS' &&
          (d['hardwareProperties'] as Map?)?['udid'] is String)
        KnownPhone(
          udid: (d['hardwareProperties'] as Map)['udid'] as String,
          identifier: d['identifier'] as String?,
          name: ((d['deviceProperties'] as Map?)?['name'] as String?) ?? 'iPhone',
          osVersion: _iosVersion((d['deviceProperties'] as Map?)?['osVersionNumber']),
          paired: (d['connectionProperties'] as Map?)?['pairingState'] == 'paired',
          tunnel: (d['connectionProperties'] as Map?)?['tunnelState'] as String?,
        ),
  ];
}

String? _iosVersion(Object? v) => v is String ? 'iOS $v' : null;
