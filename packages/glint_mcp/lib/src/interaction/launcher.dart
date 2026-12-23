import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:glint_core/glint_core.dart' show ProcessRegistry;

import '../observability/call_progress.dart';
import 'device.dart';
import 'phone_apps.dart';
import 'bounded_process.dart';

/// Raised when a launch can't complete; [logTail] holds the last `flutter run` lines.
class LaunchError implements Exception {
  LaunchError(this.message, {this.logTail, this.signing = false});
  final String message;
  final String? logTail;

  /// Xcode could not sign the build: no team, no certificate, or a bundle id another team owns.
  final bool signing;
  @override
  String toString() => 'LaunchError: $message';
}

/// Why [dir] is not a Flutter app `flutter run` can start, or null when it is.
String? flutterAppProblem(String dir) {
  final pubspec = File('$dir/pubspec.yaml');
  if (!pubspec.existsSync()) return 'no pubspec.yaml in $dir';
  final declaresFlutter =
      RegExp(r'^\s+flutter:\s*\n\s+sdk:\s*flutter', multiLine: true).hasMatch(pubspec.readAsStringSync());
  if (!declaresFlutter) return '$dir/pubspec.yaml does not depend on the flutter SDK';
  if (!File('$dir/lib/main.dart').existsSync()) return 'no lib/main.dart in $dir';
  return null;
}

/// Other `flutter run` processes debugging [deviceId], with their project folders; a phone runs one Xcode debug session at a time.
Future<List<({int pid, String dir})>> flutterRunsOn(String deviceId, {Set<int> except = const {}}) async {
  final ps = await runBounded('ps', ['-Ao', 'pid=,command='], timeout: const Duration(seconds: 5), phase: 'ps');
  final runs = <({int pid, String dir})>[];
  for (final line in '${ps.stdout}'.split('\n')) {
    final m = RegExp(r'^\s*(\d+)\s+.*flutter_tools\.snapshot (?:run|attach) .*-d ' + RegExp.escape(deviceId))
        .firstMatch(line);
    if (m == null) continue;
    final pid = int.parse(m.group(1)!);
    if (except.contains(pid)) continue;
    final cwd = await runBounded('lsof', ['-a', '-p', '$pid', '-d', 'cwd', '-Fn'],
        timeout: const Duration(seconds: 5), phase: 'lsof');
    final dir =
        '${cwd.stdout}'.split('\n').where((l) => l.startsWith('n')).map((l) => l.substring(1)).firstOrNull ?? '?';
    runs.add((pid: pid, dir: dir));
  }
  return runs;
}

/// Boots devices and starts/stops Flutter apps so `attach` can recover from cold.
class AppLauncher {
  const AppLauncher({this.flutterPath = 'flutter'});

  final String flutterPath;

  /// Boot the iOS sim (idempotent) and open Simulator; returns null on success else an error.
  Future<String?> ensureBooted(DevicePlatform platform, String deviceId) async {
    if (platform != DevicePlatform.ios) return null; // android boot deferred
    final ProcessResult boot;
    try {
      boot = await runBounded('xcrun', ['simctl', 'boot', deviceId],
          timeout: const Duration(seconds: 30), phase: 'simctl boot');
    } on Object catch (e) {
      return 'could not run simctl boot: $e';
    }
    final stderr = (boot.stderr as String?) ?? '';
    final alreadyBooted = stderr.contains('Booted'); // "current state: Booted"
    if (boot.exitCode != 0 && !alreadyBooted) {
      return 'simctl boot failed: ${stderr.trim()}';
    }
    await runBounded('open', ['-a', 'Simulator'], timeout: const Duration(seconds: 10), phase: 'opening Simulator');
    try {
      await runBounded('xcrun', ['simctl', 'bootstatus', deviceId, '-b'],
          timeout: const Duration(minutes: 3), phase: 'waiting for the simulator to finish booting');
    } on Object {
      // bootstatus just waits; proceed if unavailable.
    }
    return null;
  }

  /// `flutter run` [projectDir] on [deviceId], or with [attachTo] `flutter attach` to the app already serving that VM URI; returns the tool's VM URI + live process, throws [LaunchError] on failure/timeout.
  Future<({Uri uri, Process process})> launchApp({
    required String projectDir,
    required String deviceId,
    Uri? attachTo,
    Duration timeout = const Duration(seconds: 180),
    Duration poll = const Duration(seconds: 2),
    Duration progressEvery = const Duration(seconds: 15),
    void Function(int elapsedSec, String? phase)? onProgress,
    Map<String, String>? environment,
    Future<void> Function()? whileWaiting,
  }) async {
    final verb = attachTo == null ? 'run' : 'attach';
    final Process proc;
    try {
      proc = await startHelper(
        'flutter-run',
        flutterPath,
        [
          verb,
          '-d',
          deviceId,
          if (attachTo != null) ...['--debug-url', '$attachTo']
        ],
        device: deviceId,
        owner: projectDir,
        label: 'flutter $verb',
        workingDirectory: projectDir,
        environment: environment,
      );
    } on Object catch (e) {
      throw LaunchError('could not start `$flutterPath $verb`: $e');
    }
    var exited = false;
    unawaited(proc.exitCode.then((_) => exited = true));

    // Bounded — the listeners keep draining for the app's whole life (the
    // process outlives this call for kill_app), so accumulate only the tail.
    final out = _BoundedLog();
    proc.stdout.transform(utf8.decoder).listen(out.add);
    proc.stderr.transform(utf8.decoder).listen(out.add);

    return CallProgress.during(
      attachTo == null ? 'flutter run: building and launching the app' : 'flutter attach: connecting to the app',
      key: 'launch',
      () async {
        final start = DateTime.now();
        final deadline = start.add(timeout);
        var nextUpdate = start.add(progressEvery);
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(poll);
          CallProgress.checkAlive();
          final text = out.text;
          final uri = vmUriPattern.firstMatch(text)?.group(0);
          if (uri != null) {
            final parsed = Uri.tryParse(uri);
            if (parsed != null) return (uri: parsed, process: proc);
          }
          if (exited || _looksFailed(text)) {
            await killProcessTree(proc);
            throw LaunchError(
                'flutter $verb failed: ${failureLine(text) ?? 'see the log tail for what flutter reported'}',
                logTail: _tail(text),
                signing: _signingFailed(text));
          }
          if (whileWaiting != null && text.contains('Installing and launching')) await whileWaiting();
          final now = DateTime.now();
          if (onProgress != null && now.isAfter(nextUpdate)) {
            onProgress(now.difference(start).inSeconds, _phase(text));
            nextUpdate = now.add(progressEvery);
          }
        }
        await killProcessTree(proc);
        final phase = _phase(out.text);
        final reported = failureLine(out.text);
        throw LaunchError(
          'timed out after ${timeout.inSeconds}s waiting for the VM service'
          '${phase == null ? "" : " (last: $phase)"}'
          '${reported == null ? "" : "; flutter reported: $reported"}',
          logTail: _tail(out.text),
        );
      },
    );
  }

  /// Current `flutter run` phase — the last build/launch-phase line, else the last line.
  static String? _phase(String text) {
    final lines = text.split(RegExp(r'[\r\n]')).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    if (lines.isEmpty) return null;
    for (final l in lines.reversed) {
      if (_phaseHints.any(l.contains)) return l;
    }
    return lines.last;
  }

  static const _phaseHints = [
    'Launching',
    'Running Xcode',
    'Xcode build',
    'Building',
    'Syncing',
    'Installing',
    'Compiling',
    'Resolving',
    'Waiting for',
  ];

  /// Terminate an app: `simctl terminate` (iOS) / `am force-stop` (Android); null on success.
  Future<String?> terminateApp(DevicePlatform platform, String deviceId, String appId, {String adbPath = 'adb'}) async {
    if (platform == DevicePlatform.ios && RegExp(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}$').hasMatch(deviceId)) {
      return phoneTerminate(deviceId, appId);
    }
    try {
      final r = platform == DevicePlatform.ios
          ? await runBounded('xcrun', ['simctl', 'terminate', deviceId, appId],
              timeout: const Duration(seconds: 15), phase: 'simctl terminate')
          : await runBounded(adbPath, ['-s', deviceId, 'shell', 'am', 'force-stop', appId],
              timeout: const Duration(seconds: 10), phase: 'adb force-stop');
      if (r.exitCode != 0) {
        final err = ((r.stderr as String?) ?? '').trim();
        if (err.contains('found nothing to terminate')) return null;
        return err.isEmpty ? 'exit ${r.exitCode}' : err;
      }
      return null;
    } on Object catch (e) {
      return '$e';
    }
  }

  /// Shut down a device: `simctl shutdown` (iOS) / `adb emu kill` (Android); null on success.
  Future<String?> shutdown(DevicePlatform platform, String deviceId, {String adbPath = 'adb'}) async {
    await ProcessRegistry.instance.stopDevice(deviceId, all: true);
    try {
      final r = platform == DevicePlatform.ios
          ? await runBounded('xcrun', ['simctl', 'shutdown', deviceId],
              timeout: const Duration(seconds: 60), phase: 'simctl shutdown')
          : await runBounded(adbPath, ['-s', deviceId, 'emu', 'kill'],
              timeout: const Duration(seconds: 10), phase: 'adb emu kill');
      if (r.exitCode != 0) {
        final err = ((r.stderr as String?) ?? '').trim();
        if (err.contains('current state: Shutdown')) return null; // already off
        return err.isEmpty ? 'exit ${r.exitCode}' : err;
      }
      return null;
    } on Object catch (e) {
      return '$e';
    }
  }

  static final vmUriPattern = RegExp(
    r'http://(?:127\.0\.0\.1|localhost):\d+/[A-Za-z0-9_=+\-/]*',
  );

  static bool _signingFailed(String text) => RegExp(
        r'No profiles for|requires a development team|Failed Registering Bundle Identifier|No Account for Team|'
        r'Signing for .* requires|Provisioning profile .* doesn.t|is not available for this team|No signing certificate',
      ).hasMatch(text);

  static bool _looksFailed(String text) =>
      text.contains('Error launching application') ||
      text.contains('No supported devices connected') ||
      text.contains('Unable to find a target device') ||
      (text.contains('Gradle task') && text.contains('failed')) ||
      text.contains('the Dart compiler exited unexpectedly') ||
      text.contains('Error: No pubspec.yaml file found');

  /// The log line that says why a build or install failed, so the error's first line is the real reason.
  static String? failureLine(String text) {
    final lines = text.split(RegExp(r'[\r\n]')).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final reason = _gradleReason(lines) ?? _tieredReason(lines);
    if (reason == null) return null;
    return reason.length <= _maxFailureChars ? reason : '${reason.substring(0, _maxFailureChars - 1)}…';
  }

  static const _maxFailureChars = 300;

  /// The line under Gradle's `* What went wrong:` heading, which names the cause the `BUILD FAILED` banner hides.
  static String? _gradleReason(List<String> lines) {
    final i = lines.indexWhere((l) => l.startsWith('* What went wrong:'));
    return i == -1 || i + 1 >= lines.length ? null : lines[i + 1];
  }

  static String? _tieredReason(List<String> lines) {
    for (final tier in _failureTiers) {
      final matches = lines.where(tier.pattern.hasMatch).toList();
      if (matches.isEmpty) continue;
      final specific = matches.where((l) => !_wrapperLine.hasMatch(l)).toList();
      final pool = specific.isEmpty ? matches : specific;
      return tier.first ? pool.first : pool.last;
    }
    return null;
  }

  static final _wrapperLine = RegExp(r'Linker command failed|PhaseScriptExecution failed|BUILD FAILED');

  /// Most specific first. Build errors take the first match (the root cause), runtime errors the last.
  static final _failureTiers = [
    (pattern: RegExp(r'Failure \[|INSTALL_FAILED_'), first: false),
    (pattern: RegExp(r'FAILURE: '), first: false),
    (pattern: RegExp(r'Error \(Xcode\)|^ld: |error: '), first: true),
    (pattern: RegExp(r':\d+:\d+: Error: '), first: true),
    (pattern: RegExp(r'^Error:|^(Unhandled )?\S*Exception:|^F/'), first: false),
  ];

  static String _tail(String text, {int lines = 12}) {
    final all = text.trimRight().split('\n');
    return all.length <= lines ? all.join('\n') : all.sublist(all.length - lines).join('\n');
  }
}

/// Append-only log that keeps only the last [_cap] chars, so draining a
/// long-lived process's output never grows unbounded.
class _BoundedLog {
  static const _cap = 16384;
  String text = '';
  void add(String s) {
    text += s;
    if (text.length > _cap) text = text.substring(text.length - _cap);
  }
}
