import 'dart:io' as io;
import 'dart:math' as math;

import 'package:sqlite3/sqlite3.dart' as sql;

import '../config/db_cap_config.dart';
import 'captures_db.dart';
import 'plaintext_index.dart';

/// What a single eviction sweep dropped. Surfaced by `db_stats` as
/// `lastEviction` so the loss is visible, never silent (issue #58).
class EvictionResult {
  EvictionResult({
    required this.bytesFreed,
    required this.bodiesDropped,
    required this.logsDropped,
    required this.sessionsDropped,
    required this.oldestRetainedMs,
    required this.atMs,
    this.vacuumError,
  });

  final int bytesFreed;
  final int bodiesDropped;
  final int logsDropped;
  final int sessionsDropped;
  final int? oldestRetainedMs;
  final int atMs;
  final String? vacuumError;

  Map<String, Object?> toJson() => {
        'bytesFreed': bytesFreed,
        'bodiesDropped': bodiesDropped,
        'logsDropped': logsDropped,
        'sessionsDropped': sessionsDropped,
        if (oldestRetainedMs != null) 'oldestRetainedMs': oldestRetainedMs,
        'atMs': atMs,
        if (vacuumError != null) 'vacuumFailed': vacuumError,
        if (vacuumError != null)
          'nextStep': 'Nothing more is removed for this; free disk space or close other servers, then run db_vacuum.',
      };
}

/// Default-on rolling size cap. The capture watchdog calls [maybeSweep] on a
/// low frequency (never the hot write path); when `captures.db` exceeds the cap
/// it evicts OLDEST-first — bodies (the dense bytes), then logs, then whole
/// sessions — down to ~90% of the cap, never touching the currently-attached
/// sessions, then vacuums so the file actually shrinks.
class DbCapManager {
  DbCapManager._();
  static final DbCapManager instance = DbCapManager._();

  final CapturesDao _dao = CapturesDao();

  /// Result of the most recent sweep, or null if none has run. Read by db_stats.
  Map<String, Object?>? lastEviction;

  /// True when a cap is configured (default on). The watchdog skips entirely
  /// when this is false.
  bool get isEnabled => DbCapConfig.enabled;

  /// True once we have warned that the DB is over cap but nothing is evictable
  /// (all remaining data belongs to attached sessions). Reset after any real
  /// eviction, so the warning fires on transition, not on every sweep.
  bool _warnedNothingEvictable = false;

  /// Checks the DB size and evicts if over the cap. Returns the sweep result,
  /// or null when disabled / already under cap. [protectedSessionIds] are the
  /// currently-attached sessions, which are never evicted; neither is a session
  /// another live server process captures into. [nowMs] and [capBytes] let
  /// tests pin the timestamp and the cap.
  EvictionResult? maybeSweep({
    Set<int> protectedSessionIds = const {},
    int? nowMs,
    int? capBytes,
  }) {
    final cap = capBytes ?? DbCapConfig.maxBytes;
    if (cap == null) return null;

    final originalSize = _dao.dbSizeBytes();
    if (originalSize <= cap) return null;
    final protected = {
      ...protectedSessionIds,
      ..._dao.sessionsCapturedElsewhere(),
    };
    final target = (cap * 0.9).floor();

    final evicted = _dao.transaction(() => _evictRows(cap, target, protected));
    evicted.sessions.forEach(PlaintextIndex.instance.forget);

    var vacuumError = _tryVacuum();
    var sessionsDropped = 0;
    if (vacuumError == null && _dao.dbUsedBytes() > cap) {
      final dropped = _dao.transaction(() => _dropSessions(cap, target, protected));
      dropped.forEach(PlaintextIndex.instance.forget);
      sessionsDropped = dropped.length;
      if (sessionsDropped > 0) vacuumError = _tryVacuum();
    }

    final size = _dao.dbSizeBytes();
    final result = EvictionResult(
      bytesFreed: originalSize - size,
      bodiesDropped: evicted.bodies,
      logsDropped: evicted.logs,
      sessionsDropped: sessionsDropped,
      oldestRetainedMs: _dao.oldestRetainedRequestMs(),
      atMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      vacuumError: vacuumError,
    );
    if (vacuumError != null) {
      io.stderr.writeln(
        'glint_network: VACUUM failed, so the DB file stays ${_mb(size)}MB (cap ${_mb(cap)}MB): $vacuumError',
      );
    }

    if (vacuumError == null) {
      lastEviction?.remove('vacuumFailed');
      lastEviction?.remove('nextStep');
    }

    final droppedAnything = evicted.bodies > 0 || evicted.logs > 0 || sessionsDropped > 0;
    if (!droppedAnything) {
      if (vacuumError != null) {
        final json = result.toJson();
        _record({
          ...lastEviction ?? json,
          'vacuumFailed': json['vacuumFailed'],
          'nextStep': json['nextStep'],
        });
        return result;
      }
      // Over cap, but everything left belongs to an attached session — we never
      // evict live data. Warn once on transition; don't clobber the last real
      // eviction record with a no-op result.
      if (size > cap && !_warnedNothingEvictable) {
        _warnedNothingEvictable = true;
        io.stderr.writeln(
          'glint_network: DB is ${_mb(size)}MB (> ${_mb(cap)}MB cap) but '
          'all remaining data belongs to live session(s); cannot evict '
          'live data. Detach to let it be reclaimed, or raise the cap.',
        );
      }
      return result;
    }

    _warnedNothingEvictable = false;
    _record(result.toJson());
    io.stderr.writeln(
      'glint_network: DB over cap (${_mb(originalSize)}MB > ${_mb(cap)}MB) '
      '— evicted ${result.bodiesDropped} bodies, ${result.logsDropped} logs, '
      '${result.sessionsDropped} session(s), freed ${_mb(result.bytesFreed)}MB.',
    );
    return result;
  }

  /// Trims whichever of bodies and logs is larger until enough is freed; sized from the pages in use so free pages are not evicted for twice.
  ({int bodies, int logs, Set<int> sessions}) _evictRows(int cap, int target, Set<int> protected) {
    _dao.collectOrphanBlobs();
    var bodies = 0;
    var logs = 0;
    final sessions = <int>{};
    final used = _dao.dbUsedBytes();
    if (used <= cap) return (bodies: bodies, logs: logs, sessions: sessions);
    var need = used - target;
    var bodyBytes = _dao.evictableBodyBytes(protectedSessionIds: protected);
    var (bytes: logBytes, rows: logRows) = _dao.evictableLogSize(protectedSessionIds: protected);
    while (need > 0 && (bodyBytes > 0 || logBytes > 0)) {
      final share = math.min(need, math.max((bodyBytes - logBytes).abs(), (need + 1) ~/ 2));
      var freed = 0;
      if (bodyBytes >= logBytes) {
        final evicted = _dao.evictOldestBodies(targetBytes: share, protectedSessionIds: protected);
        freed = evicted.bytesFreed;
        bodies += evicted.dropped;
        sessions.addAll(evicted.sessions);
        bodyBytes = freed == 0 ? 0 : math.max(0, bodyBytes - freed);
      } else {
        final average = math.max(1, logBytes ~/ math.max(1, logRows));
        final dropped = _dao.evictOldestLogs(maxRows: (share / average).ceil(), protectedSessionIds: protected);
        freed = math.min(logBytes, dropped * average);
        logs += dropped;
        logRows -= dropped;
        logBytes = dropped == 0 || logRows <= 0 ? 0 : math.max(1, logBytes - freed);
      }
      need -= freed;
    }
    return (bodies: bodies, logs: logs, sessions: sessions);
  }

  /// Drops whole oldest sessions, estimated from the average size so one VACUUM covers them all.
  List<int> _dropSessions(int cap, int target, Set<int> protected) {
    final used = _dao.dbUsedBytes();
    if (used <= cap) return const [];
    final evictable = _dao.sessionIdsOldestFirst(protectedSessionIds: protected);
    if (evictable.isEmpty) return const [];
    final average = (used / evictable.length).ceil();
    final toDrop = ((used - target) / average).ceil().clamp(1, evictable.length);
    return [
      for (final id in evictable.take(toDrop))
        if (_dao.deleteSession(id)) id,
    ];
  }

  void _record(Map<String, Object?> eviction) {
    lastEviction = eviction;
    try {
      _dao.saveLastEviction(eviction);
    } on sql.SqliteException catch (e) {
      io.stderr.writeln('glint_network: could not save the eviction record: ${e.message}');
    }
  }

  String? _tryVacuum() {
    try {
      _dao.vacuum();
      return null;
    } on sql.SqliteException catch (e) {
      return e.message;
    }
  }

  static String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);
}
