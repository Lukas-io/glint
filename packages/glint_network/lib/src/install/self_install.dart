import 'dart:io' as io;

import 'package:path/path.dart' as p;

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

/// Builds the native server in a detached low-priority process; [forStorage] builds even when the launcher must stay.
Future<void> startSelfInstall({bool forStorage = false}) async {
  try {
    if (isAotBuild) return await _rebuildIfSourceChanged();
    final blocked = selfInstallBlocker() != null;
    final cache = launchingPubCache();
    if (cache == null || (blocked && !forStorage)) return;
    final store = InstallStore(cache);
    if (store.readState()?.backsOff(store.stamp(), DateTime.now()) ?? false) return;
    _startedAt = DateTime.now();
    if (await store.isLocked) return;
    await _spawnInstall([
      dartExecutable(),
      ...packageArguments(),
      io.Platform.script.toFilePath(),
      'install',
      '--background',
      if (forStorage) '--if-needed',
      if (blocked) '--keep-launcher',
    ]);
    if (!_isSet('GLINT_NETWORK_NO_JIT_NUDGE')) {
      io.stderr.writeln('glint_network: building a native server in the background for faster, self-contained '
          'starts${forStorage ? '' : ' (set $noAutoInstallEnv=true to skip)'}.');
    }
  } on Object catch (e) {
    io.stderr.writeln('glint_network: could not start the native build: $e');
  }
}

Future<void> _spawnInstall(List<String> command) async {
  try {
    await io.Process.start('nice', ['-n', '19', ...command], mode: io.ProcessStartMode.detached);
  } on io.ProcessException {
    await io.Process.start(command.first, command.sublist(1), mode: io.ProcessStartMode.detached);
  }
}

bool get _rebuildAllowed => !io.Platform.isWindows && !_isSet('CI') && !_isSet(noAutoInstallEnv);

/// A native build of a local folder rebuilds itself when that folder has changed.
Future<void> _rebuildIfSourceChanged() async {
  final store = InstallStore.running();
  final state = store?.readState();
  if (store == null || !_rebuildAllowed || !(state?.sourceChanged ?? false)) return;
  if (!InstallStore.isNative(store.readLauncher() ?? '')) return;
  if (state!.backsOff(store.rebuildStamp(state.source!), DateTime.now())) return;
  _startedAt = DateTime.now();
  if (await store.isLocked) return;
  await _spawnInstall([io.Platform.resolvedExecutable, 'install', '--background', '--rebuild']);
}

const Map<String, Object?> _building = {'state': 'building', 'nextStep': 'Nothing to do; this session keeps working.'};

Map<String, Object?> _failed(InstallStore store, InstallState? state) => {
      'state': 'failed',
      'reason': state?.reason ?? 'the build was interrupted',
      'nextStep': 'Run `glint_network install` to retry and see why (log: ${store.logPath}).',
    };

/// Whether this process set off a build that has not yet written its own record.
bool _justStarted(InstallState? state) {
  final startedAt = _startedAt;
  return startedAt != null &&
      DateTime.now().difference(startedAt) < const Duration(minutes: 1) &&
      (state == null || state.at.isBefore(startedAt));
}

Map<String, Object?> _unreadable(Object error) => {
      'state': 'failed',
      'reason': '$error',
      'nextStep': 'Fix the permissions of the pub cache `bin/.glint_network_aot` folder, then restart the MCP client.',
    };

/// The `install` block of `network_status`.
Future<Map<String, Object?>> installStatus() async {
  try {
    return isAotBuild ? await _nativeStatus() : await _launchedStatus();
  } on Object catch (e) {
    return _unreadable(e);
  }
}

Future<Map<String, Object?>> _nativeStatus() async {
  final store = InstallStore.running();
  final state = store?.readState();
  if (store == null || state == null) return {'state': 'native'};
  if (await store.isLocked || _justStarted(state)) return _building;
  final executable = state.executable;
  if (executable != null &&
      !io.Platform.resolvedExecutable.contains(p.basename(p.dirname(p.dirname(p.dirname(executable)))))) {
    return {'state': 'native', 'nextStep': 'Restart the MCP client to use the newer build.'};
  }
  if (!state.sourceChanged) return {'state': 'native'};
  if (state.status != InstallState.installed && state.stamp == store.rebuildStamp(state.source!)) {
    return _failed(store, state);
  }
  return {
    'state': 'native',
    'reason': '${state.source} changed after this server was built',
    'nextStep': 'Run `glint_network install`, then restart the MCP client.',
  };
}

Future<Map<String, Object?>> _launchedStatus() async {
  const manual = 'Run `glint_network install` for a faster start.';
  final blocker = selfInstallBlocker();
  if (blocker != null) return {'state': 'jit', 'reason': blocker, 'nextStep': manual};
  final store = InstallStore(launchingPubCache()!);
  if (await store.isLocked) return _building;
  if (InstallStore.isNative(store.readLauncher() ?? '')) {
    return {'state': 'native', 'nextStep': 'Restart the MCP client to use the native server.'};
  }
  final state = store.readState();
  if (_justStarted(state)) return _building;
  if (state != null && state.status != InstallState.installed && state.stamp == store.stamp()) {
    return _failed(store, state);
  }
  return {'state': 'jit', 'nextStep': manual};
}

/// Where the native build that will give a session without SQLite its own stands, or null when none applies.
Future<Map<String, Object?>?> storageBuildStatus() async {
  try {
    final cache = launchingPubCache();
    if (cache == null) return null;
    final store = InstallStore(cache);
    if (store.finishedBuild() != null) {
      return {'state': 'ready', 'nextStep': 'Restart the MCP client; the native server is built.'};
    }
    if (await store.isLocked) return _building;
    final state = store.readState();
    if (_justStarted(state)) return _building;
    return state == null || state.status == InstallState.installed ? null : _failed(store, state);
  } on Object catch (e) {
    return _unreadable(e);
  }
}
