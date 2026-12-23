import 'dart:io' as io;

import '../util/legacy_install.dart';
import '../util/network_env.dart';
import '../version.dart';
import 'install.dart' show dartExecutable;
import 'install_store.dart';
import 'launch_origin.dart';

const String noAutoInstallEnv = 'GLINT_NETWORK_NO_AUTO_INSTALL';

/// Why this process must not replace its own launcher, or null when it should.
String? selfInstallBlocker() {
  if (io.Platform.isWindows) return 'not supported on Windows';
  if (_isSet('CI')) return 'running under CI';
  if (_isSet(noAutoInstallEnv)) return '$noAutoInstallEnv is set';
  if (legacyUse.any) return 'started with a retired name';
  final cache = launchingPubCache();
  if (cache == null) return 'not started by the dart pub global activate launcher';
  final store = InstallStore(cache);
  final launcher = store.readLauncher();
  if (launcher == null || !InstallStore.isReplaceable(launcher)) {
    return '${store.launcherPath} was not written by pub for glint_network';
  }
  return null;
}

bool _isSet(String name) => const {'true', '1', 'yes', 'on'}.contains(networkEnv[name]?.toLowerCase());

/// When this process set off a build, so its status reads as building before the installer takes the lock.
DateTime? _startedAt;

/// Builds the native server in a detached low-priority process, which outlives this session.
Future<void> startSelfInstall() async {
  try {
    if (isAotBuild || selfInstallBlocker() != null) return;
    final store = InstallStore(launchingPubCache()!);
    if (store.readState()?.backsOff(store.stamp(), DateTime.now()) ?? false) return;
    _startedAt = DateTime.now();
    if (await store.isLocked) return;
    final command = [
      dartExecutable(),
      ...packageArguments(),
      io.Platform.script.toFilePath(),
      'install',
      '--background',
    ];
    try {
      await io.Process.start('nice', ['-n', '19', ...command], mode: io.ProcessStartMode.detached);
    } on io.ProcessException {
      await io.Process.start(command.first, command.sublist(1), mode: io.ProcessStartMode.detached);
    }
    if (!_isSet('GLINT_NETWORK_NO_JIT_NUDGE')) {
      io.stderr.writeln('glint_network: building a native server in the background for faster, self-contained '
          'starts (set $noAutoInstallEnv=true to skip).');
    }
  } on Object catch (e) {
    io.stderr.writeln('glint_network: could not start the native build: $e');
  }
}

/// The `install` block of `network_status`.
Future<Map<String, Object?>> installStatus() async {
  if (isAotBuild) return {'state': 'native'};
  const manual = 'Run `glint_network install` for a faster start.';
  final blocker = selfInstallBlocker();
  if (blocker != null) return {'state': 'jit', 'reason': blocker, 'nextStep': manual};
  final store = InstallStore(launchingPubCache()!);
  const building = {'state': 'building', 'nextStep': 'Nothing to do; this session keeps working.'};
  if (await store.isLocked) return building;
  if (InstallStore.isNative(store.readLauncher() ?? '')) {
    return {'state': 'native', 'nextStep': 'Restart the MCP client to use the native server.'};
  }
  final state = store.readState();
  final startedAt = _startedAt;
  final justStarted = startedAt != null && DateTime.now().difference(startedAt) < const Duration(minutes: 1);
  if (justStarted && (state == null || state.at.isBefore(startedAt))) return building;
  if (state != null && state.status != InstallState.installed && state.stamp == store.stamp()) {
    return {
      'state': 'failed',
      'reason': state.reason ?? 'the build was interrupted',
      'nextStep': 'Run `glint_network install` to retry and see why (log: ${store.logPath}).',
    };
  }
  return {'state': 'jit', 'nextStep': manual};
}
