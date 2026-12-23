import 'dart:async';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

import '../util/network_env.dart';
import 'captures_db.dart';
import 'database.dart';

/// Decides when bodies may be stored once in `body_blobs`, and converts older rows in the background.
///
/// A server older than schema v15 reads a shared row as having no body, so nothing is shared while one has the database open; one started after the upgrade refuses the database by itself.
class BodyStore {
  BodyStore._();
  static final instance = BodyStore._();

  static const _firstRun = Duration(seconds: 10);
  static const _interval = Duration(seconds: 60);
  static const _batchPause = Duration(milliseconds: 50);
  static const _batchesBetweenChecks = 50;

  Timer? _first;
  Timer? _periodic;
  bool _busy = false;
  String? _sharedPath;

  /// What `db_stats` says about shared body storage.
  String status = 'not checked yet';

  /// True when new bodies may go to `body_blobs`.
  bool get sharesBodies =>
      CapturesDatabase.isOpen &&
      (CapturesDatabase.instance.isEphemeral || _sharedPath == CapturesDatabase.instance.path);

  void start() {
    stop();
    _first = Timer(_firstRun, run);
    _periodic = Timer.periodic(_interval, (_) => run());
  }

  void stop() {
    _first?.cancel();
    _periodic?.cancel();
    _sharedPath = null;
  }

  /// One pass: checks who has the database open, then converts whatever is still stored inline.
  Future<void> run() async {
    if (_busy || !CapturesDatabase.isOpen || CapturesDatabase.instance.isEphemeral) return;
    _busy = true;
    final path = CapturesDatabase.instance.path;
    try {
      if (await _noOlderServer(path)) await _convert(path);
    } catch (e) {
      status = 'conversion failed, retrying later: $e';
      io.stderr.writeln('glint_network: $status');
    } finally {
      _busy = false;
    }
  }

  bool _stillOpen(String path) => CapturesDatabase.isOpen && CapturesDatabase.instance.path == path;

  Future<bool> _noOlderServer(String path) async {
    final holders = await databaseHolders(path);
    if (!_stillOpen(path)) return false;
    final unknown = holders?.difference({io.pid, ...CapturesDao().liveServerPids()});
    if (unknown != null && unknown.isEmpty) {
      _sharedPath = path;
      return true;
    }
    _sharedPath = null;
    status = unknown == null
        ? 'off: cannot list the processes that have the database open'
        : 'off: an older glint_network or another program has the database open (pid ${unknown.join(', ')})';
    return false;
  }

  Future<void> _convert(String path) async {
    final dao = CapturesDao();
    if (dao.countInlineBodies() == 0) {
      status = 'on';
      return;
    }
    if (!await _backUp(path) || !_stillOpen(path)) return;
    var after = 0;
    for (var batch = 1;; batch++) {
      if (!_stillOpen(path)) return;
      if (batch % _batchesBetweenChecks == 0 && !await _noOlderServer(path)) return;
      status = 'on; converting ${dao.countInlineBodies()} older body row(s)';
      final next = dao.convertBodies(after);
      if (next == null) break;
      after = next;
      await Future<void>.delayed(_batchPause);
    }
    dao.collectOrphanBlobs();
    try {
      dao.vacuum();
    } on sql.SqliteException catch (e) {
      io.stderr.writeln('glint_network: bodies converted; VACUUM failed (${e.message}), run db_vacuum later.');
    }
    status = 'on';
  }

  /// Copies the database before old rows are rewritten; false when the disk is too full, so nothing is converted.
  Future<bool> _backUp(String path) async {
    final off = networkEnv['GLINT_NETWORK_NO_MIGRATION_BACKUP']?.trim().toLowerCase();
    if (const {'true', '1', 'yes', 'on'}.contains(off)) return true;
    final target = p.join(p.dirname(path), 'captures.db.pre-v15.bak');
    if (io.File(target).existsSync()) return true;
    final needed = CapturesDao().dbSizeBytes() * 2;
    final free = await _freeBytes(p.dirname(path));
    if (free == null || free < needed) {
      status = 'on for new bodies; older rows not converted: a backup needs ${_gb(needed)} GB free, '
          '${free == null ? 'free space unknown' : '${_gb(free)} GB available'}';
      return false;
    }
    final epoch = CapturesDao().purgeEpoch();
    final partial = '$target.partial-${io.pid}';
    status = 'on; backing up before converting older rows';
    try {
      await _copy(path, partial);
      if (!_stillOpen(path) || CapturesDao().purgeEpoch() != epoch) return false;
      io.File(partial).renameSync(target);
      return true;
    } finally {
      if (io.File(partial).existsSync()) io.File(partial).deleteSync();
    }
  }

  static String _gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);

  static Future<void> _copy(String from, String to) => Isolate.run(() {
        final db = sql.sqlite3.open(from);
        try {
          db.execute('PRAGMA busy_timeout = 5000');
          db.execute("VACUUM INTO '${to.replaceAll("'", "''")}'");
        } finally {
          db.close();
        }
      });

  static Future<int?> _freeBytes(String dir) async {
    try {
      final result = await io.Process.run('df', ['-Pk', dir]);
      final fields = (result.stdout as String).trim().split('\n').last.split(RegExp(r'\s+'));
      final kilobytes = fields.length > 3 ? int.tryParse(fields[3]) : null;
      return kilobytes == null ? null : kilobytes * 1024;
    } on io.ProcessException {
      return null;
    }
  }
}

/// The pids that have [path] open, or null when the system cannot say; an answer that misses this process is not trusted.
Future<Set<int>?> databaseHolders(String path) async {
  for (final lsof in const ['/usr/sbin/lsof', '/usr/bin/lsof', 'lsof']) {
    try {
      final result = await io.Process.run(lsof, ['-t', '--', path]);
      final pids = {for (final line in (result.stdout as String).split('\n')) int.tryParse(line.trim())}
          .whereType<int>()
          .toSet();
      if (pids.contains(io.pid)) return pids;
    } on io.ProcessException {
      continue;
    }
  }
  return io.Platform.isLinux ? _holdersFromProc(path) : null;
}

Set<int>? _holdersFromProc(String path) {
  final target = io.File(path).resolveSymbolicLinksSync();
  final pids = <int>{};
  for (final entry in io.Directory('/proc').listSync()) {
    final pid = int.tryParse(p.basename(entry.path));
    if (pid == null) continue;
    try {
      final open = io.Directory('${entry.path}/fd').listSync(followLinks: false);
      if (open.any((fd) => fd is io.Link && fd.targetSync() == target)) pids.add(pid);
    } on io.FileSystemException {
      continue;
    }
  }
  return pids.contains(io.pid) ? pids : null;
}
