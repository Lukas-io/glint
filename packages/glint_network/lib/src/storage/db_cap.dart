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

    var evicted = _dao.transaction(() => _evictRows(cap, protected));
    if (evicted.heldBack && _dao.dbUsedBytes() > cap && _attachedFits(cap, protected)) {
      final more = _dao.transaction(() => _evictRows(cap, protected, keepReserve: false));
      evicted = (
        bodies: evicted.bodies + more.bodies,
        logs: evicted.logs + more.logs,
        sessions: {...evicted.sessions, ...more.sessions},
        heldBack: false,
      );
    }
    evicted.sessions.forEach(PlaintextIndex.instance.forget);

    var vacuumRan = false;
    String? vacuumError;
    void compact() {
      vacuumRan = true;
      vacuumError = _tryVacuum();
    }

    if (evicted.bodies > 0 || evicted.logs > 0 || _worthVacuum(cap)) compact();
    var sessionsDropped = 0;
    if (_dao.dbUsedBytes() > cap) {
      final dropped = _dao.transaction(() => _dropSessions(cap, protected));
      dropped.forEach(PlaintextIndex.instance.forget);
      sessionsDropped = dropped.length;
      if (sessionsDropped > 0) compact();
    }
    if (_dao.dbUsedBytes() > cap && _attachedFits(cap, protected)) {
      final more = _evictAnything(cap, protected);
      evicted = (
        bodies: evicted.bodies + more.bodies,
        logs: evicted.logs + more.logs,
        sessions: evicted.sessions,
        heldBack: false,
      );
      sessionsDropped += more.sessions;
      if (more.bodies > 0 || more.logs > 0 || more.sessions > 0) compact();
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

    lastEviction = _dao.lastEviction() ?? lastEviction;
    if (vacuumRan && vacuumError == null && lastEviction?['vacuumFailed'] != null) {
      _record({...lastEviction!}
        ..remove('vacuumFailed')
        ..remove('nextStep'));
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
          'nothing more can be evicted without taking live data. Detach to let it be reclaimed, or raise the cap.',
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

  /// How the one cap is split, in percent, so no kind of data can push another out.
  static const bodiesShare = 60, logsShare = 25, metadataShare = 15;

  /// Usage and limit of each kind, for `db_stats`.
  Map<String, Object?> usage(int cap) {
    final used = _dao.usedByKind();
    return {
      'bodies': {'usedBytes': used.bodies, 'limitBytes': cap * bodiesShare ~/ 100},
      'logs': {'usedBytes': used.logs, 'limitBytes': cap * logsShare ~/ 100},
      'metadata': {'usedBytes': used.metadata, 'limitBytes': cap * metadataShare ~/ 100},
    };
  }

  /// Bytes a kind over its [limit] should lose; unattached history keeps a quarter of the limit unless the cap cannot be met otherwise.
  static int _excess(int total, int history, int limit, {bool keepReserve = true}) =>
      total <= limit ? 0 : math.max(0, math.min(total - limit * 9 ~/ 10, history - (keepReserve ? limit ~/ 4 : 0)));

  /// Whether removing history can meet the cap at all; when attached data alone is over it, history is kept.
  bool _attachedFits(int cap, Set<int> protected) {
    final used = _dao.usedByKind();
    final stored = _dao.storedBodyBytes(protected);
    final overhead = (used.bodies / math.max(1, stored.all)).clamp(1.0, 3.0);
    final bodies = (stored.all - stored.history) * overhead;
    final logs = used.logs - _dao.evictableLogSize(protectedSessionIds: protected).bytes;
    final bySession = _dao.metadataBytesBySession();
    final metadata = protected.fold<int>(0, (sum, id) => sum + (bySession[id] ?? 0));
    return bodies + logs + metadata < cap;
  }

  static bool _reserveHolds(int total, int history, int limit) =>
      total > limit && history - limit ~/ 4 < total - limit * 9 ~/ 10;

  /// A VACUUM rewrites the whole file, so it runs for free pages only when they are many or enough to get under the cap.
  bool _worthVacuum(int cap) {
    final size = _dao.dbSizeBytes(), used = _dao.dbUsedBytes();
    return size - used > size ~/ 20 || (used <= cap && size > cap);
  }

  /// Trims bodies and logs, each only when over its own share; sized from the pages in use so free pages are not evicted for twice.
  ({int bodies, int logs, Set<int> sessions, bool heldBack}) _evictRows(int cap, Set<int> protected,
      {bool keepReserve = true}) {
    _dao.collectOrphanBlobs();
    const none = (bodies: 0, logs: 0, sessions: <int>{}, heldBack: false);
    if (_dao.dbUsedBytes() <= cap) return none;
    final used = _dao.usedByKind();
    final bodiesLimit = cap * bodiesShare ~/ 100, logsLimit = cap * logsShare ~/ 100;

    final stored = _dao.storedBodyBytes(protected);
    final overhead = (used.bodies / math.max(1, stored.all)).clamp(1.0, 3.0);
    final bodyHistory = (stored.history * overhead).round();
    final bodiesNeed = _excess(used.bodies, bodyHistory, bodiesLimit, keepReserve: keepReserve);
    final bodies = _dao.evictOldestBodies(targetBytes: (bodiesNeed / overhead).ceil(), protectedSessionIds: protected);

    final history = _dao.evictableLogSize(protectedSessionIds: protected);
    final logsNeed = _excess(used.logs, history.bytes, logsLimit, keepReserve: keepReserve);
    final logs = logsNeed == 0
        ? 0
        : _dao.evictOldestLogs(
            maxRows: (logsNeed * history.rows / math.max(1, history.bytes)).ceil(),
            protectedSessionIds: protected,
          );
    return (
      bodies: bodies.dropped,
      logs: logs,
      sessions: bodies.sessions,
      heldBack:
          _reserveHolds(used.bodies, bodyHistory, bodiesLimit) || _reserveHolds(used.logs, history.bytes, logsLimit),
    );
  }

  /// Drops whole oldest sessions only while request metadata is over its share.
  List<int> _dropSessions(int cap, Set<int> protected) {
    final bySession = _dao.metadataBytesBySession();
    final evictable = _dao.sessionIdsOldestFirst(protectedSessionIds: protected);
    var need = _excess(
      bySession.values.fold(0, (sum, n) => sum + n),
      evictable.fold(0, (sum, id) => sum + (bySession[id] ?? 0)),
      cap * metadataShare ~/ 100,
      keepReserve: false,
    );
    final dropped = <int>[];
    for (final id in evictable) {
      if (need <= 0) break;
      if (_dao.deleteSession(id)) dropped.add(id);
      need -= bySession[id] ?? 0;
    }
    return dropped;
  }

  /// The last resort when the shares are kept and the file is still over: unattached bodies, then logs, then sessions.
  ({int bodies, int logs, int sessions}) _evictAnything(int cap, Set<int> protected) {
    int over() => _dao.dbUsedBytes() - cap * 9 ~/ 10;
    bool fits() => _dao.dbUsedBytes() <= cap;

    final bodies = _dao.evictOldestBodies(targetBytes: over(), protectedSessionIds: protected);
    bodies.sessions.forEach(PlaintextIndex.instance.forget);
    if (bodies.dropped > 0) _dao.scrubSearchIndexes();

    var logs = 0;
    final history = _dao.evictableLogSize(protectedSessionIds: protected);
    if (!fits() && history.bytes > 0) {
      logs = _dao.evictOldestLogs(
        maxRows: (over() * history.rows / history.bytes).ceil(),
        protectedSessionIds: protected,
      );
    }

    var sessions = 0;
    while (!fits()) {
      final bySession = _dao.metadataBytesBySession();
      var need = over();
      var dropped = 0;
      for (final id in _dao.sessionIdsOldestFirst(protectedSessionIds: protected)) {
        if (need <= 0) break;
        if (!_dao.deleteSession(id)) continue;
        PlaintextIndex.instance.forget(id);
        need -= bySession[id] ?? 0;
        dropped++;
      }
      if (dropped == 0) break;
      sessions += dropped;
      _dao.scrubSearchIndexes();
    }
    return (bodies: bodies.dropped, logs: logs, sessions: sessions);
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
