import 'dart:io' as io;
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../util/data_dir.dart';
import 'install_store.dart';
import 'launch_origin.dart' show launchingPubCache, pubCacheDir;
import 'repo_layout.dart';
import '../util/legacy_install.dart';
import '../version.dart';

/// `glint_network install`: builds a native server with `dart build cli` and points the pub launcher at it, so later starts need no source, snapshot or package config. `--background` is the server's own quiet install, `--if-needed` reuses a finished build, `--keep-launcher` only builds.
Future<void> runInstall(List<String> args) async {
  final background = args.contains('--background');
  final cache = launchingPubCache() ?? InstallStore.running()?.pubCache ?? pubCacheDir();
  if (cache == null) {
    io.stderr.writeln('glint_network install: could not find the pub cache. Set PUB_CACHE or HOME and retry.');
    io.exitCode = 70;
    return;
  }
  final store = InstallStore(cache);
  io.IOSink? log;
  void say(String line) => log == null ? io.stderr.writeln(line) : log.writeln(line);
  try {
    final lock = await store.lock(wait: !background);
    if (lock == null) return;
    if (background) log = io.File(store.logPath).openWrite();
    try {
      await _install(store, args, say, log);
    } finally {
      await log?.close();
      log = null;
      lock.closeSync();
    }
  } on io.FileSystemException catch (e) {
    if (!background) {
      io.stderr.writeln('glint_network install: ${e.message} (${e.path}: ${e.osError?.message ?? 'unknown error'}).');
    }
    io.exitCode = 73;
  }
}

Future<void> _install(InstallStore store, List<String> args, void Function(String) say, io.IOSink? log) async {
  final background = args.contains('--background');
  final rebuild = args.contains('--rebuild');
  final launcherBefore = store.readLauncher();
  final previous = store.readState();
  if (rebuild && !(previous?.sourceChanged ?? false)) return;
  final stamp = rebuild ? store.rebuildStamp(previous!.source!) : store.stamp();
  if (args.contains('--if-needed') && store.finishedBuild() != null) return;
  if (background &&
      ((!rebuild && InstallStore.isNative(launcherBefore ?? '')) ||
          (previous?.backsOff(stamp, DateTime.now()) ?? false))) {
    return;
  }

  final failures = previous?.stamp == stamp ? previous!.failures + 1 : 1;
  InstallState state(String status, {_Build? built, String? reason}) => InstallState(
      status: status,
      stamp: stamp,
      at: DateTime.now(),
      failures: status == InstallState.installed ? 0 : failures,
      executable: built?.executable ?? previous?.executable,
      reason: reason,
      source: built?.source ?? previous?.source,
      kind: built?.kind ?? previous?.kind,
      builtAt: built?.at ?? previous?.builtAt,
      dart: built?.dart ?? previous?.dart);
  store.writeState(state(InstallState.building));
  final _Build built;
  try {
    built = await _build(store, previous, say, log);
    if (!args.contains('--keep-launcher')) {
      _pointLaunchers(store, built.executable, launcherBefore,
          includeLegacy: !background && !args.contains('--if-needed'));
      _writeCompiledMarker();
    }
    store.writeState(state(InstallState.installed, built: built));
  } on Object catch (e) {
    final reason = e is StateError ? e.message : '$e';
    store.writeState(state(InstallState.failed, reason: reason));
    say('glint_network install: $reason. The launcher at ${store.launcherPath} is unchanged.');
    io.exitCode = 70;
    return;
  }
  try {
    store.deleteOtherBuilds(p.dirname(p.dirname(p.dirname(built.executable))));
  } on io.FileSystemException catch (e) {
    say('glint_network install: could not remove older builds (${e.message}: ${e.path}).');
  }
  say('glint_network install: done. Restart your MCP host to use the native server.');
}

typedef _Build = ({String executable, String source, String kind, DateTime at, String dart});

/// Builds into its own folder under the store; a failed build or check removes that folder.
Future<_Build> _build(InstallStore store, InstallState? previous, void Function(String) say, io.IOSink? log) async {
  final source = _resolveSourcePath(previous);
  if (source == null) {
    throw StateError('could not locate the package source; run `dart pub global activate $packageName` first');
  }
  final started = DateTime.now();
  final dart = dartExecutable(previous?.dart);
  final buildDir = p.join(store.root, '$packageVersion-${started.millisecondsSinceEpoch}');
  final executable =
      p.join(buildDir, 'bundle', 'bin', '${p.basenameWithoutExtension(source)}${io.Platform.isWindows ? '.exe' : ''}');
  say('glint_network install: building $source to $buildDir (takes ~10-60s).');
  final stage = io.Directory.systemTemp.createTempSync('glint_network_build_');
  var good = false;
  try {
    final root = await _buildableRoot(source, stage.path, dart, say, log);
    await _runDart(
        dart, ['build', 'cli', '-t', p.join(root, 'bin', p.basename(source)), '-o', buildDir], root, say, log);
    if (!io.File(executable).existsSync()) throw StateError('the build left no executable at $executable');
    await _checkStorage(executable);
    good = true;
  } finally {
    for (final leftover in [stage, if (!good) io.Directory(buildDir)]) {
      try {
        leftover.deleteSync(recursive: true);
      } on io.FileSystemException catch (_) {}
    }
  }
  final package = p.dirname(p.dirname(source));
  return (executable: executable, source: package, kind: _sourceKind(store.pubCache, package), at: started, dart: dart);
}

String _sourceKind(String pubCache, String package) {
  if (p.isWithin(p.join(pubCache, 'hosted'), package)) return 'hosted';
  return p.isWithin(p.join(pubCache, 'git'), package) ? 'git' : InstallState.pathKind;
}

/// Hidden command a fresh build runs to prove it starts and has SQLite.
const String storageCheckCommand = 'check-storage';

Future<void> _checkStorage(String executable) async {
  final check = await io.Process.start(executable, [storageCheckCommand]);
  final errors = check.stderr.transform(io.systemEncoding.decoder).join();
  check.stdout.drain<void>().ignore();
  final code = await check.exitCode.timeout(const Duration(seconds: 60), onTimeout: () {
    check.kill(io.ProcessSignal.sigkill);
    return -1;
  });
  if (code == -1) throw StateError('the built server did not start within 60s');
  if (code != 0) throw StateError('the built server cannot use SQLite (exit $code): ${await errors}');
}

/// The `dart` command beside the VM running us; a native build uses the [recorded] one, else PATH.
String dartExecutable([String? recorded]) {
  if (isAotBuild) return recorded != null && io.File(recorded).existsSync() ? recorded : 'dart';
  final sibling = p.join(p.dirname(io.Platform.resolvedExecutable), io.Platform.isWindows ? 'dart.exe' : 'dart');
  return io.File(sibling).existsSync() ? sibling : 'dart';
}

/// Runs `dart` with its output on our stderr or in [log], killing it if it hangs.
Future<void> _runDart(String dart, List<String> args, String dir, void Function(String) say, io.IOSink? log) async {
  final process = await io.Process.start(dart, args, workingDirectory: dir);
  void forward(List<int> bytes) => log == null ? io.stderr.add(bytes) : log.add(bytes);
  final drained = Future.wait([
    process.stdout.listen(forward).asFuture<void>(),
    process.stderr.listen(forward).asFuture<void>(),
  ]);
  final code = await process.exitCode.timeout(const Duration(minutes: 10), onTimeout: () {
    process.kill(io.ProcessSignal.sigkill);
    return -1;
  });
  await drained.timeout(const Duration(seconds: 5), onTimeout: () => const []);
  if (code != 0) throw StateError('dart ${args.take(2).join(' ')} exited $code');
}

/// Swaps each launcher for a script running [executable], by rename so a killed install leaves a working one.
void _pointLaunchers(InstallStore store, String executable, String? before, {required bool includeLegacy}) {
  if (store.readLauncher() != before) throw StateError('the launcher changed during the build');
  final ext = io.Platform.isWindows ? '.bat' : '';
  final legacy = p.join(store.pubCache, 'bin', '$legacyName$ext');
  for (final target in [store.launcherPath, if (includeLegacy && io.File(legacy).existsSync()) legacy]) {
    final text = store.readLauncher(target);
    if (text != null && !InstallStore.isReplaceable(text)) {
      if (target == legacy) continue;
      throw StateError('$target was not written by pub for $packageName; run $executable directly');
    }
    final next = '$target.new-${io.pid}';
    final shim = execShim(executable, launchedAs: target == legacy ? legacyName : null);
    final header = io.Platform.isWindows ? 'rem Package: $packageName\r\n' : '# Package: $packageName\n';
    io.File(next).writeAsStringSync(shim.replaceFirst('\n', '\n$header'));
    if (!io.Platform.isWindows) io.Process.runSync('chmod', ['0755', next]);
    io.File(next).renameSync(target);
  }
}

/// Resolves the path to `bin/glint_network.dart` inside the currently-
/// running install. Under the JIT wrapper, `Platform.script` points at the
/// activated source file directly. Under an already-compiled AOT binary
/// we still want to re-compile from the same source location — derived
/// via the pub-cache structure
/// (`<pub_cache>/git/glint_network-*/bin/glint_network.dart`).
String? _resolveSourcePath(InstallState? previous) {
  final script = io.Platform.script.toFilePath();
  if (script.endsWith('.dart') && io.File(script).existsSync()) {
    final current = p.join(p.dirname(script), 'glint_network.dart');
    return p.basename(script) == '$legacyName.dart' && io.File(current).existsSync() ? current : script;
  }

  final recorded = previous?.source;
  if (isAotBuild && recorded != null) {
    final entry = p.join(recorded, 'bin', 'glint_network.dart');
    if (io.File(entry).existsSync()) return entry;
    throw StateError('the ${previous!.kind} source this server was built from is gone ($recorded); run '
        '`dart pub global activate $packageName`, or with `-s path <folder>` for a local copy, then `$packageName install`');
  }

  final installed = _installedPackageSource();
  if (installed != null) return installed;
  final cache = (launchingPubCache() ?? pubCacheDir());
  if (cache == null) return null;
  final hosted =
      io.File(p.join(cache, 'hosted', 'pub.dev', '$packageName-$packageVersion', 'bin', 'glint_network.dart'));
  if (hosted.existsSync()) return hosted.path;
  final gitDir = io.Directory(p.join(cache, 'git'));
  if (!gitDir.existsSync()) return null;
  return newestPubCacheSource(gitDir);
}

/// `bin/glint_network.dart` of the package the running snapshot was activated from, found through its package config; null in a compiled binary.
String? _installedPackageSource() {
  try {
    final lib = Isolate.resolvePackageUriSync(Uri.parse('package:$packageName/'));
    if (lib == null) return null;
    final source = io.File(p.join(p.dirname(p.normalize(lib.toFilePath())), 'bin', 'glint_network.dart'));
    return source.existsSync() ? source.path : null;
  } on Object {
    return null;
  }
}

/// A package root `dart build cli` can build [source] in: its own in a checkout, else a copy outside the pub cache, where pub refuses to work.
Future<String> _buildableRoot(
    String source, String stageDir, String dart, void Function(String) say, io.IOSink? log) async {
  final root = p.dirname(p.dirname(source));
  final workspace = _workspaceAbove(root);
  final needsWorkspace = io.File(p.join(root, 'pubspec.yaml'))
      .readAsStringSync()
      .contains(RegExp(r'^resolution:\s*workspace', multiLine: true));
  final cache = (launchingPubCache() ?? pubCacheDir());
  final cached = cache != null && p.isWithin(cache, root);
  if (!cached && (!needsWorkspace || workspace != null)) return root;
  final staged = p.join(stageDir, 'src');
  final packageDir = workspace == null ? staged : p.join(staged, p.relative(root, from: workspace));
  if (workspace == null) {
    _copyTree(io.Directory(root), io.Directory(staged));
    final pubspec = io.File(p.join(staged, 'pubspec.yaml'));
    pubspec.writeAsStringSync(
        pubspec.readAsStringSync().replaceAll(RegExp(r'^resolution:\s*workspace\s*$', multiLine: true), ''));
  } else {
    _copyTree(io.Directory(p.join(workspace, 'packages')), io.Directory(p.join(staged, 'packages')));
    io.File(p.join(workspace, 'pubspec.yaml')).copySync(p.join(staged, 'pubspec.yaml'));
  }
  await _runDart(dart, ['pub', 'get'], packageDir, say, log);
  return packageDir;
}

/// The directory above [root] holding the workspace pubspec that lists it, or null.
String? _workspaceAbove(String root) {
  var dir = p.dirname(root);
  for (var i = 0; i < 4; i++) {
    final pubspec = io.File(p.join(dir, 'pubspec.yaml'));
    if (pubspec.existsSync() && pubspec.readAsStringSync().contains(RegExp(r'^workspace:', multiLine: true))) {
      return dir;
    }
    final parent = p.dirname(dir);
    if (parent == dir) break;
    dir = parent;
  }
  return null;
}

void _copyTree(io.Directory from, io.Directory to) {
  to.createSync(recursive: true);
  for (final entity in from.listSync(followLinks: false)) {
    final target = p.join(to.path, p.basename(entity.path));
    if (entity is io.Directory) {
      if (const {'.dart_tool', '.build', 'build', 'target'}.contains(p.basename(entity.path))) continue;
      _copyTree(entity, io.Directory(target));
    } else if (entity is io.File) {
      entity.copySync(target);
    }
  }
}

/// The newest entry point pub has checked out under [gitDir]: `glint-<commit>/packages/glint_network/bin/glint_network.dart`, or the old repository's `flutter_network_mcp-<commit>/bin/flutter_network_mcp.dart`.
String? newestPubCacheSource(io.Directory gitDir) {
  io.File? newest;
  var newestStamp = DateTime.fromMillisecondsSinceEpoch(0);
  for (final entity in gitDir.listSync()) {
    if (entity is! io.Directory) continue;
    final name = p.basename(entity.path);
    final String candidatePath;
    if (name.startsWith(repoCheckoutPrefix)) {
      candidatePath = p.join(entity.path, packageGitPath, 'bin', 'glint_network.dart');
    } else if (name.startsWith('$legacyName-')) {
      candidatePath = p.join(entity.path, 'bin', '$legacyName.dart');
    } else {
      continue;
    }
    final candidate = io.File(candidatePath);
    if (!candidate.existsSync()) continue;
    final stamp = candidate.lastModifiedSync();
    if (stamp.isAfter(newestStamp)) {
      newestStamp = stamp;
      newest = candidate;
    }
  }
  return newest?.path;
}

/// The launcher script that runs the native binary; [launchedAs] tells the server which command started it.
String execShim(String exePath, {String? launchedAs, bool? windows}) => windows ?? io.Platform.isWindows
    ? '@echo off\r\n${launchedAs == null ? '' : 'set $launchedAsEnv=$launchedAs\r\n'}"$exePath" %*\r\n'
    : '#!/bin/sh\n${launchedAs == null ? '' : '$launchedAsEnv=$launchedAs '}exec "$exePath" "\$@"\n';

/// Writes `<data-dir>/.compiled` (one-line ISO timestamp). Used by the
/// `update` subcommand to know the user prefers an AOT binary after the
/// next `pub global activate`. Errors are silent — the marker is a hint,
/// not a hard requirement.
void _writeCompiledMarker() {
  try {
    final dir = _resolveDataDir();
    if (dir == null) return;
    final dirHandle = io.Directory(dir);
    if (!dirHandle.existsSync()) {
      dirHandle.createSync(recursive: true);
    }
    io.File(p.join(dir, '.compiled')).writeAsStringSync(
      DateTime.now().toUtc().toIso8601String(),
    );
  } catch (_) {/* silent — marker is best-effort */}
}

/// Returns the canonical data-dir path. Delegates to the shared util in
/// `lib/src/util/data_dir.dart` so install + telemetry + DB all agree on
/// where the user's state lives.
String? _resolveDataDir() => resolveCandidateDataDir();

/// Public for the `update` subcommand: returns true iff the user previously
/// ran `install` (so update should re-compile after re-activating).
bool wantsAotAfterUpdate() {
  final dir = _resolveDataDir();
  if (dir == null) return false;
  return io.File(p.join(dir, '.compiled')).existsSync();
}
