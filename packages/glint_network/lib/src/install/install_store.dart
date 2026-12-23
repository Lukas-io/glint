import 'dart:convert';
import 'dart:io' as io;

import 'package:path/path.dart' as p;

import '../version.dart';
import 'repo_layout.dart';

/// The native builds under one pub cache: their folder, lock, state record and the launcher that runs them.
class InstallStore {
  InstallStore(this.pubCache);

  final String pubCache;

  String get root => p.join(pubCache, 'bin', '.glint_network_aot');
  String get logPath => p.join(root, 'install.log');
  String get launcherPath => p.join(pubCache, 'bin', io.Platform.isWindows ? '$packageName.bat' : packageName);
  io.File get _lockFile => io.File(p.join(root, 'lock'));
  io.File get _stateFile => io.File(p.join(root, 'state.json'));

  InstallState? readState() {
    try {
      return InstallState.fromJson(jsonDecode(_stateFile.readAsStringSync()) as Map<String, Object?>);
    } on Object {
      return null;
    }
  }

  void writeState(InstallState state) {
    io.Directory(root).createSync(recursive: true);
    final partial = io.File('${_stateFile.path}.${io.pid}')..writeAsStringSync(jsonEncode(state.toJson()));
    partial.renameSync(_stateFile.path);
  }

  /// The errno values that mean another process holds a lock: EACCES, EAGAIN on Linux and macOS, and Windows' lock violation.
  static const _heldErrors = {11, 13, 33, 35};

  /// Takes the one install lock, which the system releases if the holder dies; null when [wait] is false and it is held.
  Future<io.RandomAccessFile?> lock({required bool wait}) async {
    io.Directory(root).createSync(recursive: true);
    final handle = _lockFile.openSync(mode: io.FileMode.append);
    try {
      return await handle.lock(wait ? io.FileLock.blockingExclusive : io.FileLock.exclusive);
    } on io.FileSystemException catch (e) {
      handle.closeSync();
      if (!wait && _heldErrors.contains(e.osError?.errorCode)) return null;
      rethrow;
    }
  }

  Future<bool> get isLocked async {
    if (!_lockFile.existsSync()) return false;
    final handle = await lock(wait: false);
    handle?.closeSync();
    return handle == null;
  }

  /// The executable of a build that can be used now, or null.
  String? finishedBuild() {
    final state = readState();
    final executable = state?.executable;
    if (state?.status != InstallState.installed || executable == null || !io.File(executable).existsSync()) return null;
    return state!.stamp == stamp() || isNative(readLauncher() ?? '') ? executable : null;
  }

  /// The store holding the running native build, or null when this binary lives elsewhere.
  static InstallStore? running() {
    final executable = io.Platform.resolvedExecutable;
    final at = executable.indexOf('${p.separator}bin${p.separator}.glint_network_aot${p.separator}');
    return at < 0 ? null : InstallStore(executable.substring(0, at));
  }

  /// The launcher's text, or null when there is none.
  String? readLauncher([String? path]) {
    try {
      return io.File(path ?? launcherPath).readAsStringSync();
    } on Exception {
      return null;
    }
  }

  /// Whether pub wrote [launcher] for this package, or we did.
  static bool isReplaceable(String launcher) =>
      RegExp('^(# |rem )Package: $packageName\\s*\$', multiLine: true).hasMatch(launcher) || isNative(launcher);

  static bool isNative(String launcher) => launcher.contains('.glint_network_aot');

  /// Which build a failure or a result belongs to; a new version, SDK or activation changes it.
  String stamp() {
    final launcher = io.File(launcherPath);
    final written = launcher.existsSync() ? launcher.lastModifiedSync().millisecondsSinceEpoch : 0;
    return '$packageVersion ${io.Platform.version.split(' ').first} $written';
  }

  /// [stamp] for a rebuild from a changed path source, so a further edit is not held back by an earlier failure.
  String rebuildStamp(String source) => '${stamp()} ${newestIn(source).millisecondsSinceEpoch}';

  /// When the pubspec, `bin` or `lib` of the package at [source] last changed.
  static DateTime newestIn(String source) {
    var newest = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      final files = [
        io.File(p.join(source, 'pubspec.yaml')),
        for (final dir in ['bin', 'lib'])
          ...io.Directory(p.join(source, dir)).listSync(recursive: true).whereType<io.File>(),
      ];
      for (final file in files) {
        final written = file.lastModifiedSync();
        if (written.isAfter(newest)) newest = written;
      }
    } on io.FileSystemException {
      return newest;
    }
    return newest;
  }

  /// Removes builds other than [keep] that no launcher runs, including what a killed install left behind.
  void deleteOtherBuilds(String keep) {
    final launchers = io.Directory(p.dirname(root))
        .listSync()
        .whereType<io.File>()
        .where((f) => f.lengthSync() < 4096)
        .map((f) => readLauncher(f.path) ?? '')
        .toList();
    for (final entity in io.Directory(root).listSync()) {
      if (entity is! io.Directory || p.equals(entity.path, keep)) continue;
      if (launchers.any((text) => text.contains('${entity.path}${p.separator}'))) continue;
      try {
        entity.deleteSync(recursive: true);
      } on io.FileSystemException {
        continue;
      }
    }
  }
}

class InstallState {
  InstallState(
      {required this.status,
      required this.stamp,
      required this.at,
      this.failures = 0,
      this.executable,
      this.reason,
      this.source,
      this.kind,
      this.builtAt,
      this.dart});

  factory InstallState.fromJson(Map<String, Object?> json) => InstallState(
        status: json['status']! as String,
        stamp: json['stamp']! as String,
        at: DateTime.fromMillisecondsSinceEpoch(json['at']! as int),
        failures: json['failures'] as int? ?? 0,
        executable: json['executable'] as String?,
        reason: json['reason'] as String?,
        source: json['source'] as String?,
        kind: json['kind'] as String?,
        builtAt: json['builtAt'] == null ? null : DateTime.fromMillisecondsSinceEpoch(json['builtAt']! as int),
        dart: json['dart'] as String?,
      );

  static const building = 'building';
  static const installed = 'installed';
  static const failed = 'failed';
  static const pathKind = 'path';

  final String status;
  final String stamp;
  final DateTime at;
  final int failures;
  final String? executable;
  final String? reason;

  /// The package root the last good build came from, how it was installed (`path`, `git`, `hosted`), when, and by which `dart`.
  final String? source;
  final String? kind;
  final DateTime? builtAt;
  final String? dart;

  /// Whether a path source that still exists has changed since the build.
  bool get sourceChanged =>
      kind == pathKind && source != null && builtAt != null && InstallStore.newestIn(source!).isAfter(builtAt!);

  Map<String, Object?> toJson() => {
        'status': status,
        'stamp': stamp,
        'at': at.millisecondsSinceEpoch,
        'failures': failures,
        if (executable != null) 'executable': executable,
        if (reason != null) 'reason': reason,
        if (source != null) 'source': source,
        if (kind != null) 'kind': kind,
        if (builtAt != null) 'builtAt': builtAt!.millisecondsSinceEpoch,
        if (dart != null) 'dart': dart,
      };

  /// Whether this failed or interrupted attempt at [current] is too recent to try again.
  bool backsOff(String current, DateTime now) {
    if (status == installed || stamp != current || failures == 0) return false;
    final hours = failures > 5 ? 24 : 1 << (failures - 1);
    return now.difference(at) < Duration(hours: hours);
  }
}
