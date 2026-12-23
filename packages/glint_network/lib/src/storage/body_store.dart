import 'dart:async';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

import '../state/session.dart';
import '../util/network_env.dart';
import 'captures_db.dart';
import 'database.dart';

/// Decides when bodies may be stored once in `body_blobs`, and converts older rows in the background.
///
/// Older servers read a shared row as bodiless, so nothing is shared while one has the database open; 0.11.0 and later refuse v15 when started afterwards, 0.10.0 and earlier do not.
class BodyStore {
  BodyStore._();
  static final instance = BodyStore._();

  static const _firstRun = Duration(seconds: 10);
  static const _interval = Duration(seconds: 60);
  static const _batchPause = Duration(milliseconds: 50);
  static const _batchesBetweenChecks = 50;
  final _backupRetry = _Backoff(), _compactRetry = _Backoff();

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
    _backupRetry.clear();
    _compactRetry.clear();
  }

  /// One pass: checks who has the database open, then converts whatever is still stored inline.
  Future<void> run() async {
    if (_busy || !CapturesDatabase.isOpen || CapturesDatabase.instance.isEphemeral) return;
    _busy = true;
    final path = CapturesDatabase.instance.path;
    try {
      CapturesDatabase.instance.register();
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
    final first = !dao.bodiesConverted;
    final pending = dao.countInlineBodies();
    if (pending == 0) {
      if (first) dao.markBodiesConverted();
      status = 'on';
      await _compact(path, dao);
      return;
    }
    if (first && (_backupRetry.waiting || !await _backUp(path) || !_stillOpen(path))) return;
    var after = 0;
    for (var batch = 1;; batch++) {
      if (!_stillOpen(path)) return;
      if (batch % _batchesBetweenChecks == 0 && !await _noOlderServer(path)) return;
      status = 'on; converting $pending older body row(s)';
      final next = dao.convertBodies(after);
      if (next == null) break;
      after = next;
      await Future<void>.delayed(_batchPause);
    }
    dao.collectOrphanBlobs();
    status = 'on';
    if (first) dao.markBodiesConverted();
    await _compact(path, dao);
  }

  /// Shrinks the file once after the conversion, on another isolate, and only while nothing captures into it.
  Future<void> _compact(String path, CapturesDao dao) async {
    if (dao.bodiesCompacted || _compactRetry.waiting) return;
    final registry = SessionRegistry.instance;
    if (registry.attaching > 0 || registry.attached.isNotEmpty || dao.sessionsCapturedElsewhere().isNotEmpty) {
      status = 'on; the file is compacted once nothing is capturing';
      return;
    }
    try {
      await _vacuum(path);
      if (_stillOpen(path)) CapturesDao().markBodiesCompacted();
      status = 'on';
    } on sql.SqliteException catch (e) {
      _compactRetry.fail();
      io.stderr.writeln('glint_network: bodies converted; VACUUM failed (${e.message}), retrying later.');
    }
  }

  /// Copies the database before old rows are rewritten; false when the disk is too full, so nothing is converted.
  Future<bool> _backUp(String path) async {
    final off = networkEnv['GLINT_NETWORK_NO_MIGRATION_BACKUP']?.trim().toLowerCase();
    if (const {'true', '1', 'yes', 'on'}.contains(off)) return true;
    CapturesDatabase.removeDeadPartials(p.dirname(path));
    final target = p.join(p.dirname(path), 'captures.db.pre-v15.bak');
    if (io.File(target).existsSync()) return true;
    final needed = CapturesDao().dbSizeBytes() * 2;
    final free = await _freeBytes(p.dirname(path));
    if (!_stillOpen(path)) return false;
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
      if (!_stillOpen(path) || CapturesDao().purgeEpoch() != epoch || !io.File(partial).existsSync()) return false;
      io.File(partial).renameSync(target);
      _backupRetry.clear();
      return true;
    } catch (_) {
      if (!_stillOpen(path) || CapturesDao().purgeEpoch() != epoch) return false;
      _backupRetry.fail();
      rethrow;
    } finally {
      try {
        io.File(partial).deleteSync();
      } on io.FileSystemException {
        // Already renamed or deleted by a purge.
      }
    }
  }

  static String _gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);

  /// Copies [from] as a schema v14 database, with shared bodies put back inline, so the release before this one can open it.
  static Future<void> _copy(String from, String to) => Isolate.run(() {
        _onDatabase(from, (db) => db.execute("VACUUM INTO '${to.replaceAll("'", "''")}'"));
        _onDatabase(to, mode: sql.OpenMode.readWrite, (db) {
          db.execute('BEGIN');
          db.execute('UPDATE http_bodies SET bytes=(SELECT b.bytes FROM body_blobs b WHERE b.id=http_bodies.blob_id), '
              'blob_id=NULL WHERE blob_id IS NOT NULL');
          db.execute("UPDATE _meta SET value='14' WHERE key='schema_version'");
          db.execute('COMMIT');
        });
      });

  static Future<void> _vacuum(String path) => Isolate.run(() => _onDatabase(path, (db) {
        db.execute('PRAGMA temp_store = FILE');
        db.execute("INSERT INTO http_search(http_search) VALUES ('optimize')");
        db.execute('VACUUM');
        db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      }));

  static void _onDatabase(String path, void Function(sql.Database) body,
      {sql.OpenMode mode = sql.OpenMode.readWriteCreate}) {
    final db = sql.sqlite3.open(path, mode: mode);
    try {
      db.execute('PRAGMA busy_timeout = 5000');
      body(db);
    } finally {
      db.close();
    }
  }

  static Future<int?> _freeBytes(String dir) async {
    final output = await _outputOf('df', ['-Pk', dir]);
    final fields = output?.trim().split('\n').last.split(RegExp(r'\s+')) ?? const [];
    final kilobytes = fields.length > 3 ? int.tryParse(fields[3]) : null;
    return kilobytes == null ? null : kilobytes * 1024;
  }
}

/// Waits a minute after a failure and twice as long after each further one, up to an hour.
class _Backoff {
  static const _first = Duration(minutes: 1), _most = Duration(hours: 1);
  Duration _next = _first;
  DateTime? _until;

  bool get waiting => _until != null && DateTime.now().isBefore(_until!);

  void fail() {
    _until = DateTime.now().add(_next);
    _next = _next * 2 > _most ? _most : _next * 2;
  }

  void clear() {
    _until = null;
    _next = _first;
  }
}

const _commandTimeout = Duration(seconds: 10);

/// What [command] prints, or null when it is missing or takes longer than [_commandTimeout] and is killed.
Future<String?> _outputOf(String command, List<String> args) async {
  final io.Process process;
  try {
    process = await io.Process.start(command, args);
  } on io.ProcessException {
    return null;
  }
  final output = process.stdout.transform(io.systemEncoding.decoder).join();
  unawaited(process.stderr.drain<void>());
  try {
    await process.exitCode.timeout(_commandTimeout);
    return await output.timeout(_commandTimeout);
  } on TimeoutException {
    process.kill(io.ProcessSignal.sigkill);
    return null;
  }
}

/// The pids that have [path] open, or null when the system cannot say; an answer that misses this process is not trusted.
Future<Set<int>?> databaseHolders(String path) async {
  for (final lsof in const ['/usr/sbin/lsof', '/usr/bin/lsof', 'lsof']) {
    final output = await _outputOf(lsof, ['-t', '--', path]);
    final pids = {for (final line in (output ?? '').split('\n')) int.tryParse(line.trim())}.whereType<int>().toSet();
    if (pids.contains(io.pid)) return pids;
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
