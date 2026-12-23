import 'dart:convert';
import 'dart:io' as io;
import 'dart:math' as math;
// ignore: unused_import — Uint8List used in BLOB type check below.
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:vm_service/vm_service.dart';

import '../util/body_status.dart';
import '../util/http_timing.dart';
import 'body_eviction.dart';
import 'body_store.dart';
import 'database.dart';
import '../util/searchable_text.dart';
import '../util/body_decoder.dart';
import '../util/path_template.dart';
import '../util/secret_redactor.dart';
import '../util/mocked.dart';
import 'package:glint_core/glint_core.dart' show warpMockHeader;

/// Typed accessors for the captures database. Holds no state of its own —
/// all calls go directly through [CapturesDatabase.instance].
class CapturesDao {
  sql.Database get _db => CapturesDatabase.instance.raw;

  int createSession({
    required String? appName,
    required String? vmServiceUri,
    required String? isolateId,
    required String? projectPath,
  }) {
    // #97: reuse the open row for this VM URI when one exists, so several
    // server processes attaching to the same app do not each create a
    // duplicate session. A UNIQUE index on the live URI (schema v12) makes
    // this race-safe across processes on the shared DB.
    if (vmServiceUri != null) {
      final existing = _db.select(
        'SELECT id FROM sessions WHERE vm_service_uri=? AND ended_at IS NULL '
        'ORDER BY id LIMIT 1',
        [vmServiceUri],
      );
      if (existing.isNotEmpty) return existing.first['id'] as int;
    }
    try {
      _db.execute(
        'INSERT INTO sessions(started_at, app_name, vm_service_uri, isolate_id, project_path) VALUES (?,?,?,?,?)',
        [DateTime.now().millisecondsSinceEpoch, appName, vmServiceUri, isolateId, projectPath],
      );
      return _db.lastInsertRowId;
    } on sql.SqliteException {
      // Lost a cross-process insert race on the unique index: reuse the winner.
      if (vmServiceUri != null) {
        final r = _db.select(
          'SELECT id FROM sessions WHERE vm_service_uri=? AND ended_at IS NULL '
          'ORDER BY id LIMIT 1',
          [vmServiceUri],
        );
        if (r.isNotEmpty) return r.first['id'] as int;
      }
      rethrow;
    }
  }

  void endSession(int sessionId) {
    _db.execute(
      'UPDATE sessions SET ended_at=? WHERE id=? AND ended_at IS NULL',
      [DateTime.now().millisecondsSinceEpoch, sessionId],
    );
  }

  /// Records that this server process ([pid], default this one) captures into [sessionId].
  void attachProcess(int sessionId, {int? pid}) {
    _db.execute(
      'INSERT OR REPLACE INTO session_attachments(session_id, pid, attached_at) '
      'VALUES (?,?,?)',
      [sessionId, pid ?? io.pid, DateTime.now().millisecondsSinceEpoch],
    );
  }

  /// This process stops capturing into [sessionId] but leaves the row open (detach keep:true), so no other process treats it as still being captured here.
  void releaseAttachment(int sessionId, {int? pid}) {
    _db.execute(
      'DELETE FROM session_attachments WHERE session_id=? AND pid=?',
      [sessionId, pid ?? io.pid],
    );
  }

  /// This process stops capturing into [sessionId]; the row ends only when no other live process still captures into it. Returns whether it ended.
  bool leaveSession(int sessionId, {int? pid}) {
    _db.execute(
      'DELETE FROM session_attachments WHERE session_id=? AND pid=?',
      [sessionId, pid ?? io.pid],
    );
    _pruneDeadAttachments(sessionId: sessionId);
    final others = _db.select(
      'SELECT COUNT(*) AS n FROM session_attachments WHERE session_id=?',
      [sessionId],
    ).first['n'] as int;
    if (others > 0) return false;
    endSession(sessionId);
    return true;
  }

  /// Server processes other than this one still capturing into [sessionId].
  int otherAttachedProcesses(int sessionId) {
    _pruneDeadAttachments(sessionId: sessionId);
    return _db.select(
      'SELECT COUNT(*) AS n FROM session_attachments WHERE session_id=? AND pid<>?',
      [sessionId, io.pid],
    ).first['n'] as int;
  }

  /// Sessions a live server process other than this one captures into.
  Set<int> sessionsCapturedElsewhere() {
    _pruneDeadAttachments();
    return {
      for (final r in _db.select('SELECT DISTINCT session_id FROM session_attachments WHERE pid<>?', [io.pid]))
        r['session_id'] as int,
    };
  }

  void _pruneDeadAttachments({int? sessionId}) {
    final rows = _db.select(
      sessionId == null
          ? 'SELECT pid, MIN(attached_at) AS since FROM session_attachments GROUP BY pid'
          : 'SELECT pid, MIN(attached_at) AS since FROM session_attachments '
              'WHERE session_id=? GROUP BY pid',
      [if (sessionId != null) sessionId],
    );
    final attachedAt = {
      for (final r in rows) r['pid'] as int: r['since'] as int,
    };
    final alive = livePids(attachedAt);
    for (final pid in attachedAt.keys) {
      if (!alive.contains(pid)) {
        _db.execute('DELETE FROM session_attachments WHERE pid=?', [pid]);
      }
    }
  }

  /// Ends session rows left open by processes that are gone (crash, kill, or a failed attach that never registered), except [keepOpen]; a row another live server process still captures into stays open. Returns how many were closed. Run once at startup, before anything attaches.
  int endOrphanedSessions({Set<int> keepOpen = const {}}) {
    _pruneDeadAttachments();
    final placeholders = keepOpen.isEmpty ? '' : ' AND id NOT IN (${List.filled(keepOpen.length, '?').join(',')})';
    const orphan = 'ended_at IS NULL AND id NOT IN '
        '(SELECT session_id FROM session_attachments)';
    final now = DateTime.now().millisecondsSinceEpoch;
    final n = _db
        .select(
          'SELECT COUNT(*) AS n FROM sessions WHERE $orphan$placeholders',
          keepOpen.toList(),
        )
        .first['n'] as int;
    if (n == 0) return 0;
    _db.execute(
      "UPDATE sessions SET ended_at=?, note=COALESCE(note || ' ', '') || '[orphaned]' "
      'WHERE $orphan$placeholders',
      [now, ...keepOpen],
    );
    return n;
  }

  /// Repoints an existing session row at a new VM service URI / isolate after
  /// a hot-restart reattach (issue #16), so captures keep flowing into the
  /// same session id instead of starting a new row each restart.
  /// Returns the session id to keep capturing into: [id], or the open row another server process already created for [vmServiceUri], in which case this process leaves [id].
  int repointSession(
    int id, {
    required String? vmServiceUri,
    required String? isolateId,
  }) {
    // ended_at=NULL: a full app relaunch closes the old VM socket, which
    // the RC4 death handler records as session end — a successful repoint
    // means the same logical session is live again.
    try {
      _db.execute(
        'UPDATE sessions SET vm_service_uri=?, isolate_id=?, ended_at=NULL '
        'WHERE id=?',
        [vmServiceUri, isolateId, id],
      );
      return id;
    } on sql.SqliteException {
      final other = _db.select(
        'SELECT id FROM sessions WHERE vm_service_uri=? AND ended_at IS NULL '
        'AND id<>? ORDER BY id LIMIT 1',
        [vmServiceUri, id],
      );
      if (other.isEmpty) rethrow;
      leaveSession(id);
      return other.first['id'] as int;
    }
  }

  List<Map<String, Object?>> listSessions({
    String? projectPath,
    String? appNameContains,
    int? sinceMs,
    int limit = 20,
  }) {
    final clauses = <String>[];
    final params = <Object?>[];
    if (projectPath != null) {
      clauses.add('project_path = ?');
      params.add(projectPath);
    }
    if (appNameContains != null && appNameContains.isNotEmpty) {
      clauses.add('LOWER(app_name) LIKE ?');
      params.add('%${appNameContains.toLowerCase()}%');
    }
    if (sinceMs != null) {
      clauses.add('started_at >= ?');
      params.add(sinceMs);
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    final rows = _db.select(
      'SELECT s.id, s.started_at, s.ended_at, s.app_name, s.vm_service_uri, s.isolate_id, s.project_path, s.note, '
      '(SELECT COUNT(*) FROM http_requests h WHERE h.session_id=s.id) AS http_count, '
      '(SELECT COUNT(*) FROM socket_events sk WHERE sk.session_id=s.id) AS socket_count, '
      '(SELECT COUNT(*) FROM websocket_connections w WHERE w.session_id=s.id) AS websocket_count, '
      '(SELECT COUNT(*) FROM log_records l WHERE l.session_id=s.id) AS log_count '
      'FROM sessions s$where ORDER BY started_at DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  Map<String, Object?>? getSession(int id) {
    final rows = _db.select('SELECT * FROM sessions WHERE id=?', [id]);
    if (rows.isEmpty) return null;
    return _rowToMap(rows.first);
  }

  /// Like [getSession] but joins COUNT subqueries for http_count,
  /// socket_count, log_count, alert_count. Use when you need per-session
  /// counts for one specific id (dry-run summaries, export, etc.).
  Map<String, Object?>? getSessionWithCounts(int id) {
    final rows = _db.select(
      'SELECT s.*, '
      '(SELECT COUNT(*) FROM http_requests h WHERE h.session_id=s.id) AS http_count, '
      '(SELECT COUNT(*) FROM socket_events sk WHERE sk.session_id=s.id) AS socket_count, '
      '(SELECT COUNT(*) FROM websocket_connections w WHERE w.session_id=s.id) AS websocket_count, '
      '(SELECT COUNT(*) FROM log_records l WHERE l.session_id=s.id) AS log_count, '
      '(SELECT COUNT(*) FROM alerts a WHERE a.session_id=s.id) AS alert_count '
      'FROM sessions s WHERE s.id=?',
      [id],
    );
    if (rows.isEmpty) return null;
    return _rowToMap(rows.first);
  }

  /// Upserts a request summary. Returns true if a new row was inserted.
  ///
  /// [isolateId] (Phase 8 / v4) tags the row with the isolate that produced
  /// the request. NULL is preserved for back-compat with pre-v4 rows.
  /// On UPDATE the isolate_id is `COALESCE(excluded.isolate_id, isolate_id)`
  /// — once tagged, a row keeps its isolate even if a follow-up upsert
  /// arrives without the tag.
  bool upsertHttpRequest(
    int sessionId,
    HttpProfileRequest r, {
    String? isolateId,
  }) {
    final secretNames = storeSecrets() ? const <String>{} : _cachedRedactedHeaderSet();
    final marker = mockMarkerOf(r);
    final headersReq = r.request != null && !r.request!.hasError
        ? jsonEncode(redactHeaderValues(r.request!.headers ?? {}, secretNames))
        : marker == null
            ? null
            : jsonEncode({
                warpMockHeader: [marker]
              });
    final headersResp = r.response != null && !r.response!.hasError
        ? jsonEncode(redactHeaderValues(r.response!.headers ?? {}, secretNames))
        : null;
    final contentType = _firstHeader(r.response?.headers, 'content-type') ??
        _firstHeader(r.request?.hasError == true ? null : r.request?.headers, 'content-type');
    // D7/F22: dart:io collapses a followed redirect chain into ONE profile
    // entry; the hops live in response.redirects. Persist them so
    // network_get can show the chain and HAR export can fill redirectURL.
    final redirects = r.response?.redirects;
    final redirectsJson = (redirects != null && redirects.isNotEmpty) ? jsonEncode(redirects) : null;
    // RC1: exchange end, not request-upload end — see util/http_timing.dart.
    // In-flight requests persist NULL end/duration; the poller's
    // updatedSince cursor re-delivers them when the response completes and
    // the upsert refreshes end_us/duration_us to the real values.
    final endUs = exchangeEndTime(r)?.microsecondsSinceEpoch;
    final startUs = r.startTime.microsecondsSinceEpoch;
    final durationUs = endUs == null ? null : endUs - startUs;

    final before = _db.select(
      'SELECT 1 FROM http_requests WHERE session_id=? AND vm_id=?',
      [sessionId, r.id],
    );
    final isNew = before.isEmpty;

    _db.execute(
      'INSERT INTO http_requests(session_id, vm_id, isolate_id, method, url, host, path, status_code, reason_phrase, start_us, end_us, duration_us, request_size, response_size, content_type, request_headers_json, response_headers_json, has_error, redirects_json) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) '
      'ON CONFLICT(session_id, vm_id) DO UPDATE SET '
      '  isolate_id=COALESCE(excluded.isolate_id, isolate_id), '
      '  method=excluded.method, url=excluded.url, host=excluded.host, path=excluded.path, '
      '  status_code=excluded.status_code, reason_phrase=excluded.reason_phrase, '
      '  end_us=excluded.end_us, duration_us=excluded.duration_us, '
      '  request_size=excluded.request_size, response_size=excluded.response_size, '
      '  content_type=excluded.content_type, '
      '  request_headers_json=excluded.request_headers_json, '
      '  response_headers_json=excluded.response_headers_json, '
      '  has_error=excluded.has_error, '
      '  redirects_json=COALESCE(excluded.redirects_json, redirects_json), '
      '  bodies_fetched=CASE WHEN end_us IS NULL AND excluded.end_us IS NOT NULL THEN 0 ELSE bodies_fetched END, '
      '  body_fetch_attempts=CASE WHEN end_us IS NULL AND excluded.end_us IS NOT NULL THEN 0 ELSE body_fetch_attempts END',
      [
        sessionId,
        r.id,
        isolateId,
        r.method,
        r.uri.toString(),
        r.uri.host,
        r.uri.path,
        r.response?.statusCode,
        r.response?.reasonPhrase,
        startUs,
        endUs,
        durationUs,
        r.request?.hasError == true ? null : r.request?.contentLength,
        r.response?.hasError == true ? null : r.response?.contentLength,
        contentType,
        headersReq,
        headersResp,
        ((r.request?.hasError ?? false) || (r.response?.hasError ?? false)) ? 1 : 0,
        redirectsJson,
      ],
    );
    return isNew;
  }

  /// Stores the bodies present and marks the row fetched; returns the sides indexed in `body_search`, which `http_search` then leaves out.
  Set<String> storeBodies(int sessionId, HttpProfileRequest r, {bool searchable = true}) => transaction(() {
        final request = r.request?.hasError == true ? null : r.request?.headers;
        final response = r.response?.hasError == true ? null : r.response?.headers;
        final shared = <String>{};
        for (final (which, bytes, headers) in [
          ('request', r.requestBody, request),
          ('response', r.responseBody, response),
        ]) {
          if (bytes == null || bytes.isEmpty) continue;
          if (_writeBody(sessionId, r.id, which, bytes,
              searchable: searchable && _indexable(bytes, _firstHeader(headers, 'content-type')))) {
            shared.add(which);
          }
          _db.execute(
            'UPDATE http_requests SET ${removedColumn(which)}=0 WHERE session_id=? AND vm_id=?',
            [sessionId, r.id],
          );
        }
        _db.execute('UPDATE http_requests SET bodies_fetched=1 WHERE session_id=? AND vm_id=?', [sessionId, r.id]);
        return shared;
      });

  static bool _indexable(Uint8List bytes, String? contentType) {
    if (searchableText(bytes, contentType) == null || bytes.contains(0)) return false;
    try {
      utf8.decode(bytes);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// Waits up to [within] for the write lock without blocking other calls; false when another writer, like the one-time compaction, still holds it.
  Future<bool> waitUntilWritable(Duration within) async {
    final until = DateTime.now().add(within);
    while (!_writable()) {
      if (DateTime.now().isAfter(until)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return true;
  }

  bool _writable() {
    final timeout = _db.select('PRAGMA busy_timeout').first.values.first as int;
    _db.execute('PRAGMA busy_timeout = 0');
    try {
      _db.execute('BEGIN IMMEDIATE');
      _db.execute('ROLLBACK');
      return true;
    } on sql.SqliteException catch (e) {
      if (e.resultCode == 5 || e.resultCode == 6) return false;
      rethrow;
    } finally {
      _db.execute('PRAGMA busy_timeout = $timeout');
    }
  }

  /// Runs [body] in one IMMEDIATE transaction, or inside the caller's if one is open.
  T transaction<T>(T Function() body) {
    if (!_db.autocommit) return body();
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Writes one body, shared when [BodyStore] allows it; true when `body_search` covers its text. An upsert, because REPLACE skips the delete triggers.
  bool _writeBody(int sessionId, String vmId, String which, Uint8List bytes, {required bool searchable}) {
    final blobId = BodyStore.instance.sharesBodies ? _putBlob(bytes, searchable: searchable) : null;
    _db.execute(
      'INSERT INTO http_bodies(session_id, vm_id, which, bytes, size, blob_id) VALUES (?,?,?,?,?,?) '
      'ON CONFLICT(session_id, vm_id, which) DO UPDATE SET '
      'bytes=excluded.bytes, size=excluded.size, blob_id=excluded.blob_id',
      [sessionId, vmId, which, blobId == null ? bytes : null, bytes.length, blobId],
    );
    return blobId != null && searchable;
  }

  int _putBlob(Uint8List bytes, {required bool searchable}) => _db.select(
        'INSERT INTO body_blobs(hash, size, searchable, bytes) VALUES (?,?,?,?) '
        'ON CONFLICT(hash) DO UPDATE SET searchable=MAX(searchable, excluded.searchable) RETURNING id',
        [Uint8List.fromList(sha256.convert(bytes).bytes), bytes.length, searchable ? 1 : 0, bytes],
      ).first['id'] as int;

  /// Body rows still holding their own bytes.
  int countInlineBodies() => _db
      .select('SELECT COUNT(*) AS n FROM http_bodies h JOIN http_requests r '
          'ON r.session_id=h.session_id AND r.vm_id=h.vm_id WHERE h.blob_id IS NULL AND h.bytes IS NOT NULL')
      .first['n'] as int;

  /// Moves the next batch of inline rows after rowid [after] into `body_blobs`; returns the last rowid done, or null when none are left.
  int? convertBodies(int after, {int limit = 100, int maxBytes = 8 * 1024 * 1024}) => transaction(() {
        final rows = _db.select(
          'SELECT h.rowid AS rid, h.session_id, h.vm_id, h.which, r.request_headers_json, '
          'r.response_headers_json, r.content_type FROM http_bodies h '
          'JOIN http_requests r ON r.session_id=h.session_id AND r.vm_id=h.vm_id '
          'WHERE h.rowid > ? AND h.blob_id IS NULL AND h.bytes IS NOT NULL ORDER BY h.rowid LIMIT ?',
          [after, limit],
        );
        int? last;
        var moved = 0;
        for (final row in rows) {
          final id = row['rid'] as int;
          final which = row['which'] as String;
          final raw = _db.select('SELECT bytes FROM http_bodies WHERE rowid=?', [id]).first['bytes'];
          final bytes = raw is Uint8List ? raw : utf8.encode(raw as String);
          final searchable = _indexable(bytes, storedContentType(_rowToMap(row), which));
          _db.execute(
            'UPDATE http_bodies SET blob_id=?, bytes=NULL WHERE rowid=?',
            [_putBlob(bytes, searchable: searchable), id],
          );
          if (searchable) _blankIndexedText(row['session_id'] as int, row['vm_id'] as String, which);
          last = id;
          moved += bytes.length;
          if (moved >= maxBytes) break;
        }
        return last;
      });

  /// Drops blobs no row points at, which an older process replacing a row leaves behind.
  void collectOrphanBlobs() => _db
      .execute('DELETE FROM body_blobs WHERE NOT EXISTS (SELECT 1 FROM http_bodies h WHERE h.blob_id=body_blobs.id)');

  /// Processes of this schema version that registered on opening the database and are still running.
  Set<int> liveServerPids() => livePids({
        for (final r in _db.select('SELECT pid, started_at FROM server_processes'))
          r['pid'] as int: r['started_at'] as int,
      });

  /// Merges both search indexes, which is what takes deleted words out of their pages.
  void scrubSearchIndexes() {
    _db.execute("INSERT INTO http_search(http_search) VALUES ('optimize')");
    _db.execute("INSERT INTO body_search(body_search) VALUES ('optimize')");
  }

  /// True once the older rows have been moved to `body_blobs`, after which no backup or VACUUM runs for stragglers.
  bool get bodiesConverted => _meta('bodies_converted') != null;

  void markBodiesConverted() =>
      _db.execute("INSERT OR REPLACE INTO _meta(key, value) VALUES ('bodies_converted', '1')");

  /// True once the space the conversion freed has been given back, so a start after an interrupted one tries again.
  bool get bodiesCompacted => _meta('bodies_compacted') != null;

  void markBodiesCompacted() =>
      _db.execute("INSERT OR REPLACE INTO _meta(key, value) VALUES ('bodies_compacted', '1')");

  /// Counts purges, so a backup copied across one is thrown away.
  String? purgeEpoch() => _meta('purge_epoch');

  void saveLastEviction(Map<String, Object?> eviction) =>
      _db.execute("INSERT OR REPLACE INTO _meta(key, value) VALUES ('last_eviction', ?)", [jsonEncode(eviction)]);

  Map<String, Object?>? lastEviction() {
    final raw = _meta('last_eviction');
    return raw == null ? null : jsonDecode(raw) as Map<String, Object?>;
  }

  String? _meta(String key) {
    final rows = _db.select('SELECT value FROM _meta WHERE key=?', [key]);
    return rows.isEmpty ? null : rows.first['value']?.toString();
  }

  static const String _bodyRowsSql = 'SELECT h.which AS which, COALESCE(h.bytes, b.bytes) AS bytes, '
      'b.searchable AS shared FROM http_bodies h LEFT JOIN body_blobs b ON b.id=h.blob_id '
      'WHERE h.session_id=? AND h.vm_id=?';

  /// Every stored body of one request, as `which`, `bytes` and `shared`.
  List<sql.Row> bodyRows(int sessionId, String vmId) => _db.select(_bodyRowsSql, [sessionId, vmId]).toList();

  /// One entry returned by [pendingBodyFetches] — carries the vm_id plus the
  /// isolate_id the request was originally captured from so the writer can
  /// route the body backfill RPC to the right isolate (v4+), and whether the
  /// request was response-complete (`end_us` set) at query time.
  ///
  /// `isolateId` is nullable: pre-v4 rows and rows captured before isolate
  /// tagging stay NULL. The writer falls back to the first known isolate.
  /// (Record-typed alias so the public DAO surface stays explicit.)
  ///
  /// Requests are eligible while under [maxAttempts]: complete ones (`end_us`
  /// set) at once, response-incomplete ones once they are older than
  /// [staleBeforeUs]. This rescues chunked / gzip responses the
  /// dart:io profiler never marks complete, without spinning forever on
  /// genuinely body-less or transport-invisible ones. Pass `staleBeforeUs:
  /// null` to restore the legacy "complete rows only" behaviour.
  // ignore: library_private_types_in_public_api
  List<({String vmId, String? isolateId, bool isComplete})> pendingBodyFetches(
    int sessionId, {
    int limit = 50,
    int? staleBeforeUs,
    int maxAttempts = 3,
  }) {
    final rows = _db.select(
      'SELECT vm_id, isolate_id, (end_us IS NOT NULL) AS is_complete '
      'FROM http_requests '
      'WHERE session_id=? AND bodies_fetched=0 AND body_fetch_attempts < ? AND ('
      '  end_us IS NOT NULL '
      '  OR (? IS NOT NULL AND start_us IS NOT NULL AND start_us < ?)'
      ') '
      'ORDER BY body_fetch_attempts, (end_us IS NULL), COALESCE(end_us, start_us) ASC LIMIT ?',
      [sessionId, maxAttempts, staleBeforeUs, staleBeforeUs, limit],
    );
    return [
      for (final r in rows)
        (
          vmId: r['vm_id'] as String,
          isolateId: r['isolate_id'] as String?,
          isComplete: (r['is_complete'] as int? ?? 0) != 0,
        ),
    ];
  }

  /// How many requests in a session have a body that was never stored or was removed.
  /// Used to qualify search's "everything is indexed" claim (#100): body text
  /// is only searchable once persisted, so unpersisted bodies mean a
  /// response-content miss cannot be treated as a definite absence.
  int countUnpersistedBodies(int sessionId) {
    final r = _db.select(
      'SELECT COUNT(*) AS n FROM http_requests '
      'WHERE session_id=? AND (bodies_fetched=0 OR request_removed IN ($evictedBody, $purgedBody) '
      'OR response_removed IN ($evictedBody, $purgedBody))',
      [sessionId],
    );
    return r.first['n'] as int;
  }

  /// Marks a request's bodies as terminally fetched (success, or a complete
  /// request that genuinely has no body, e.g. 204 / HEAD) so it leaves the
  /// backfill queue.
  void markBodiesFetched(int sessionId, String vmId) {
    _db.execute(
      'UPDATE http_requests SET bodies_fetched=1 WHERE session_id=? AND vm_id=?',
      [sessionId, vmId],
    );
  }

  /// Records a failed or empty backfill attempt so [pendingBodyFetches] eventually stops re-polling it.
  void bumpBodyFetchAttempt(int sessionId, String vmId) {
    _db.execute(
      'UPDATE http_requests SET body_fetch_attempts = body_fetch_attempts + 1 '
      'WHERE session_id=? AND vm_id=?',
      [sessionId, vmId],
    );
  }

  List<Map<String, Object?>> queryHttpRequests({
    required int sessionId,
    int? sinceUs,
    int? beforeUs,
    List<String>? methods,
    String? hostContains,
    int? statusMin,
    int? statusMax,
    String? isolateId,
    int limit = 50,
  }) {
    final clauses = <String>['session_id = ?'];
    final params = <Object?>[sessionId];
    if (sinceUs != null) {
      clauses.add('start_us > ?');
      params.add(sinceUs);
    }
    // D4 (audit RC7/F6): descending page bound. History reads are
    // newest-first, so paging DEEPER means going OLDER — `since` alone
    // could never reach past row `limit`.
    if (beforeUs != null) {
      clauses.add('start_us < ?');
      params.add(beforeUs);
    }
    if (methods != null && methods.isNotEmpty) {
      final placeholders = List.filled(methods.length, '?').join(',');
      clauses.add('UPPER(method) IN ($placeholders)');
      params.addAll(methods.map((m) => m.toUpperCase()));
    }
    if (hostContains != null && hostContains.isNotEmpty) {
      clauses.add('LOWER(host) LIKE ?');
      params.add('%${hostContains.toLowerCase()}%');
    }
    if (statusMin != null) {
      clauses.add('status_code >= ?');
      params.add(statusMin);
    }
    if (statusMax != null) {
      clauses.add('status_code <= ?');
      params.add(statusMax);
    }
    if (isolateId != null && isolateId.isNotEmpty) {
      clauses.add('isolate_id = ?');
      params.add(isolateId);
    }
    final rows = _db.select(
      'SELECT * FROM http_requests WHERE ${clauses.join(' AND ')} ORDER BY start_us DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  Map<String, Object?>? getHttpRequest(int sessionId, String vmId) {
    final rows = _db.select(
      'SELECT * FROM http_requests WHERE session_id=? AND vm_id=?',
      [sessionId, vmId],
    );
    if (rows.isEmpty) return null;
    return _rowToMap(rows.first);
  }

  Uint8List? getBody(int sessionId, String vmId, String which) {
    final rows = _db.select('$_bodyRowsSql AND h.which=?', [sessionId, vmId, which]);
    if (rows.isEmpty) return null;
    final raw = rows.first['bytes'];
    if (raw is Uint8List) return raw;
    if (raw is List<int>) return Uint8List.fromList(raw);
    return null;
  }

  /// The body text the search index holds for a request that has no stored body, or null.
  Uint8List? getIndexedText(int sessionId, String vmId, String which) {
    final column = which == 'request' ? 'content_request' : 'content_response';
    final rows = _db.select(
      'SELECT s.$column AS text FROM http_search_map m JOIN http_search s ON s.rowid = m.rowid '
      'WHERE m.session_id=? AND m.vm_id=? AND NOT EXISTS '
      '(SELECT 1 FROM http_bodies b WHERE b.session_id=m.session_id AND b.vm_id=m.vm_id AND b.which=?)',
      [sessionId, vmId, which],
    );
    final text = rows.isEmpty ? null : rows.first['text'] as String?;
    return text == null || text.isEmpty ? null : utf8.encode(text);
  }

  /// The sides of a request that can still be read, from a body row or from indexed text.
  Set<String> readableSides(int sessionId, String vmId) => {
        for (final which in const ['request', 'response'])
          if (_db.select('SELECT 1 FROM http_bodies WHERE session_id=? AND vm_id=? AND which=? AND size > 0',
                  [sessionId, vmId, which]).isNotEmpty ||
              getIndexedText(sessionId, vmId, which) != null)
            which,
      };

  void upsertSocket(
    int sessionId,
    SocketStatistic s, {
    String? isolateId,
  }) {
    _db.execute(
      'INSERT INTO socket_events(session_id, vm_id, isolate_id, socket_type, address, port, start_us, end_us, last_read_us, last_write_us, read_bytes, write_bytes) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?) '
      'ON CONFLICT(session_id, vm_id) DO UPDATE SET '
      '  isolate_id=COALESCE(excluded.isolate_id, isolate_id), '
      '  end_us=excluded.end_us, last_read_us=excluded.last_read_us, last_write_us=excluded.last_write_us, '
      '  read_bytes=excluded.read_bytes, write_bytes=excluded.write_bytes',
      [
        sessionId,
        s.id,
        isolateId,
        s.socketType,
        s.address,
        s.port,
        s.startTime,
        s.endTime,
        s.lastReadTime,
        s.lastWriteTime,
        s.readBytes,
        s.writeBytes,
      ],
    );
  }

  List<Map<String, Object?>> querySockets({
    required int sessionId,
    String? isolateId,
    int limit = 50,
  }) {
    final clauses = <String>['session_id = ?'];
    final params = <Object?>[sessionId];
    if (isolateId != null && isolateId.isNotEmpty) {
      clauses.add('isolate_id = ?');
      params.add(isolateId);
    }
    final rows = _db.select(
      'SELECT * FROM socket_events WHERE ${clauses.join(' AND ')} ORDER BY start_us DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  Map<String, Object?>? getSocket(int sessionId, String vmId) {
    final rows = _db.select(
      'SELECT * FROM socket_events WHERE session_id=? AND vm_id=?',
      [sessionId, vmId],
    );
    if (rows.isEmpty) return null;
    return _rowToMap(rows.first);
  }

  /// Records a `WebSocket.Connect` begin; a later end or a re-delivery never overwrites what is known.
  void wsConnectStarted(
    int sessionId, {
    required String connKey,
    required String? isolateId,
    required String? uri,
    required int startedUs,
  }) {
    _db.execute(
      'INSERT INTO websocket_connections(session_id, conn_key, isolate_id, uri, connect_started_us, state) '
      "VALUES (?,?,?,?,?,'connecting') "
      'ON CONFLICT(session_id, conn_key) DO UPDATE SET '
      '  uri=COALESCE(uri, excluded.uri), '
      '  connect_started_us=COALESCE(connect_started_us, excluded.connect_started_us)',
      [sessionId, connKey, isolateId, uri, startedUs],
    );
  }

  /// Records a `WebSocket.Connect` end: `open` on success, `failed` with [error] otherwise.
  void wsConnectFinished(
    int sessionId, {
    required String connKey,
    required String? isolateId,
    required int endUs,
    String? error,
    int? httpStatus,
  }) {
    final state = error == null ? 'open' : 'failed';
    _db.execute(
      'INSERT INTO websocket_connections(session_id, conn_key, isolate_id, opened_us, closed_us, error, http_status, state) '
      'VALUES (?,?,?,?,?,?,?,?) '
      'ON CONFLICT(session_id, conn_key) DO UPDATE SET '
      '  opened_us=COALESCE(opened_us, excluded.opened_us), '
      '  closed_us=COALESCE(closed_us, excluded.closed_us), '
      '  error=COALESCE(error, excluded.error), '
      '  http_status=COALESCE(http_status, excluded.http_status), '
      "  state=CASE WHEN state='connecting' THEN excluded.state ELSE state END",
      [
        sessionId,
        connKey,
        isolateId,
        error == null ? endUs : null,
        error == null ? null : endUs,
        error,
        httpStatus,
        state,
      ],
    );
  }

  /// The row already bound to dart:io's per-isolate [connectionId], if any.
  String? wsConnKeyFor(int sessionId, String? isolateId, int connectionId) {
    final rows = _db.select(
      'SELECT conn_key FROM websocket_connections '
      'WHERE session_id=? AND isolate_id IS ? AND connection_id=? LIMIT 1',
      [sessionId, isolateId, connectionId],
    );
    return rows.isEmpty ? null : rows.first['conn_key'] as String;
  }

  /// Binds [connectionId] to a still unbound connect on [isolateId] that opened by [firstSeenUs]. dart:io numbers WebSockets consecutively in the order their connects finish, so the gap to the nearest bound number picks the connect; without one the earliest waiting connect is taken and marked `inferred`.
  ({String connKey, bool inferred})? wsBindConnection(
    int sessionId, {
    required String? isolateId,
    required int connectionId,
    required int firstSeenUs,
  }) {
    Map<String, Object?>? bound(String op, String order) {
      final rows = _db.select(
        'SELECT connection_id, opened_us FROM websocket_connections '
        'WHERE session_id=? AND isolate_id IS ? AND connection_id $op ? '
        'ORDER BY connection_id $order LIMIT 1',
        [sessionId, isolateId, connectionId],
      );
      return rows.isEmpty ? null : _rowToMap(rows.first);
    }

    final lower = bound('<', 'DESC');
    final upper = bound('>', 'ASC');
    final lowerOpened = lower?['opened_us'] as int?;
    final upperOpened = upper?['opened_us'] as int?;
    final candidates = _db
        .select(
          'SELECT conn_key FROM websocket_connections '
          "WHERE session_id=? AND isolate_id IS ? AND connection_id IS NULL AND state='open' "
          'AND opened_us <= ? AND opened_us > ? AND opened_us < ? ORDER BY opened_us, id',
          [
            sessionId,
            isolateId,
            firstSeenUs,
            lowerOpened ?? -1,
            upperOpened ?? firstSeenUs + 1,
          ],
        )
        .map((r) => r['conn_key'] as String)
        .toList();
    if (candidates.isEmpty) return null;
    final gap = lowerOpened == null ? null : connectionId - (lower!['connection_id'] as int) - 1;
    final byGap = gap != null && gap >= 0 && gap < candidates.length;
    final inferred = candidates.length > 1 && !byGap;
    final key = candidates[byGap ? gap : 0];
    _db.execute(
      'UPDATE websocket_connections SET connection_id=?, uri_inferred=? '
      'WHERE session_id=? AND conn_key=? AND connection_id IS NULL',
      [connectionId, inferred ? 1 : 0, sessionId, key],
    );
    if (_db.updatedRows == 1) return (connKey: key, inferred: inferred);
    final raced = wsConnKeyFor(sessionId, isolateId, connectionId);
    return raced == null ? null : (connKey: raced, inferred: false);
  }

  /// A row for a connection whose connect this capture never saw (opened before attach).
  void wsConnectionSeen(
    int sessionId, {
    required String connKey,
    required String? isolateId,
    required int connectionId,
  }) {
    _db.execute(
      'INSERT OR IGNORE INTO websocket_connections(session_id, conn_key, isolate_id, connection_id, state) '
      "VALUES (?,?,?,?,'open')",
      [sessionId, connKey, isolateId, connectionId],
    );
  }

  /// Stores one message, ping, pong, close or error event; false when another process already stored it.
  bool insertWsMessage(
    int sessionId, {
    required String connKey,
    required int tsUs,
    required String kind,
    String? direction,
    int? bytes,
    String? detail,
    required String dedupKey,
  }) {
    _db.execute(
      'INSERT OR IGNORE INTO websocket_messages(session_id, conn_key, ts_us, direction, kind, bytes, detail, dedup_key) '
      'VALUES (?,?,?,?,?,?,?,?)',
      [sessionId, connKey, tsUs, direction, kind, bytes, detail, dedupKey],
    );
    return _db.updatedRows == 1;
  }

  /// Marks the connection closed; the first close seen (app or server) names who closed it.
  void wsConnectionClosed(
    int sessionId, {
    required String connKey,
    required int tsUs,
    int? code,
    String? reason,
    String? closedBy,
  }) {
    _db.execute(
      'UPDATE websocket_connections SET '
      '  closed_us=COALESCE(closed_us, ?), close_code=COALESCE(close_code, ?), '
      '  close_reason=COALESCE(close_reason, ?), closed_by=COALESCE(closed_by, ?), '
      "  state='closed' "
      'WHERE session_id=? AND conn_key=?',
      [tsUs, code, reason, closedBy, sessionId, connKey],
    );
  }

  /// Records a transport error on an open connection.
  void wsConnectionError(int sessionId, {required String connKey, required String error}) {
    _db.execute(
      'UPDATE websocket_connections SET error=COALESCE(error, ?), '
      "state=CASE WHEN state='closed' THEN state ELSE 'error' END "
      'WHERE session_id=? AND conn_key=?',
      [error, sessionId, connKey],
    );
  }

  static const _wsConnectionColumns = 'c.*, COUNT(m.id) AS events, '
      "SUM(CASE WHEN m.direction='out' AND m.kind IN ('text','binary') THEN 1 ELSE 0 END) AS sent, "
      "SUM(CASE WHEN m.direction='in' AND m.kind IN ('text','binary') THEN 1 ELSE 0 END) AS received, "
      "SUM(CASE WHEN m.direction='out' AND m.kind IN ('text','binary') THEN COALESCE(m.bytes,0) ELSE 0 END) AS bytes_sent, "
      "SUM(CASE WHEN m.direction='in' AND m.kind IN ('text','binary') THEN COALESCE(m.bytes,0) ELSE 0 END) AS bytes_received, "
      'MIN(m.ts_us) AS first_us, MAX(m.ts_us) AS last_us';

  /// Connections of a session with message counts and byte totals, newest first.
  List<Map<String, Object?>> queryWsConnections({
    required int sessionId,
    String? uriContains,
    String? state,
    int limit = 50,
  }) {
    final clauses = <String>['c.session_id = ?'];
    final params = <Object?>[sessionId];
    if (uriContains != null && uriContains.isNotEmpty) {
      clauses.add('LOWER(c.uri) LIKE ?');
      params.add('%${uriContains.toLowerCase()}%');
    }
    if (state != null && state.isNotEmpty) {
      clauses.add('c.state = ?');
      params.add(state);
    }
    final rows = _db.select(
      'SELECT $_wsConnectionColumns FROM websocket_connections c '
      'LEFT JOIN websocket_messages m ON m.session_id=c.session_id AND m.conn_key=c.conn_key '
      'WHERE ${clauses.join(' AND ')} GROUP BY c.id '
      'ORDER BY COALESCE(c.connect_started_us, c.opened_us, MIN(m.ts_us)) DESC, c.id DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// One connection by its row id, with the same totals as [queryWsConnections].
  Map<String, Object?>? getWsConnection(int sessionId, int id) {
    final rows = _db.select(
      'SELECT $_wsConnectionColumns FROM websocket_connections c '
      'LEFT JOIN websocket_messages m ON m.session_id=c.session_id AND m.conn_key=c.conn_key '
      'WHERE c.session_id=? AND c.id=? GROUP BY c.id',
      [sessionId, id],
    );
    return rows.isEmpty ? null : _rowToMap(rows.first);
  }

  /// A connection's events in time order, after [afterId] when paging.
  List<Map<String, Object?>> queryWsMessages({
    required int sessionId,
    required String connKey,
    String? kind,
    String? direction,
    int? afterId,
    int limit = 100,
  }) {
    final clauses = <String>['session_id = ?', 'conn_key = ?'];
    final params = <Object?>[sessionId, connKey];
    if (kind != null && kind.isNotEmpty) {
      clauses.add('kind = ?');
      params.add(kind);
    }
    if (direction != null && direction.isNotEmpty) {
      clauses.add('direction = ?');
      params.add(direction);
    }
    if (afterId != null) {
      clauses.add('id > ?');
      params.add(afterId);
    }
    final rows = _db.select(
      'SELECT id, ts_us, direction, kind, bytes, detail FROM websocket_messages '
      'WHERE ${clauses.join(' AND ')} ORDER BY ts_us, id LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// The new row id, or null when another process already stored this record.
  int? insertLog({
    required int sessionId,
    required int timestampMs,
    required String source,
    int? level,
    String? logger,
    required String message,
    String? error,
    String? stackTrace,
    String? isolateId,
    String? dedupKey,
  }) {
    // Every server process sharing the session receives the same record; the dedup key keeps one copy.
    _db.execute(
      'INSERT OR IGNORE INTO log_records(session_id, isolate_id, timestamp_ms, source, level, logger, message, error, stack_trace, dedup_key) VALUES (?,?,?,?,?,?,?,?,?,?)',
      [sessionId, isolateId, timestampMs, source, level, logger, message, error, stackTrace, dedupKey],
    );
    return _db.updatedRows == 0 ? null : _db.lastInsertRowId;
  }

  List<Map<String, Object?>> queryLogs({
    required int sessionId,
    int? sinceId,
    int? levelMin,
    String? loggerContains,
    List<String>? messageContains,
    String? source,
    String? isolateId,
    int limit = 100,
  }) {
    final clauses = <String>['session_id = ?'];
    final params = <Object?>[sessionId];
    if (sinceId != null) {
      clauses.add('id > ?');
      params.add(sinceId);
    }
    if (levelMin != null) {
      clauses.add('(level IS NULL OR level >= ?)');
      params.add(levelMin);
    }
    if (loggerContains != null && loggerContains.isNotEmpty) {
      clauses.add('LOWER(logger) LIKE ?');
      params.add('%${loggerContains.toLowerCase()}%');
    }
    final msgTerms =
        messageContains?.where((t) => t.trim().isNotEmpty).map((t) => t.toLowerCase()).toList() ?? const [];
    if (msgTerms.isNotEmpty) {
      final ors = List.filled(msgTerms.length, 'LOWER(message) LIKE ?');
      clauses.add('(${ors.join(' OR ')})');
      params.addAll(msgTerms.map((t) => '%$t%'));
    }
    if (source != null && source.isNotEmpty) {
      clauses.add('source = ?');
      params.add(source);
    }
    if (isolateId != null && isolateId.isNotEmpty) {
      clauses.add('isolate_id = ?');
      params.add(isolateId);
    }
    final rows = _db.select(
      'SELECT * FROM log_records WHERE ${clauses.join(' AND ')} ORDER BY id DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// Log records within +/- [windowMs] of [anchorMs], nearest first (#18).
  /// Reads persisted `log_records`, so it works for both live and history.
  List<Map<String, Object?>> logsNear({
    required int sessionId,
    required int anchorMs,
    required int windowMs,
    String? isolateId,
    int limit = 20,
  }) {
    final clauses = <String>[
      'session_id = ?',
      'timestamp_ms IS NOT NULL',
      'timestamp_ms BETWEEN ? AND ?',
    ];
    final params = <Object?>[sessionId, anchorMs - windowMs, anchorMs + windowMs];
    if (isolateId != null && isolateId.isNotEmpty) {
      clauses.add('isolate_id = ?');
      params.add(isolateId);
    }
    final rows = _db.select(
      'SELECT * FROM log_records WHERE ${clauses.join(' AND ')} '
      'ORDER BY ABS(timestamp_ms - ?) ASC LIMIT ?',
      [...params, anchorMs, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// HTTP requests whose start time is within +/- [windowMs] of [anchorMs],
  /// nearest first (#18). `start_us` is microseconds; the window is converted.
  List<Map<String, Object?>> httpRequestsNear({
    required int sessionId,
    required int anchorMs,
    required int windowMs,
    String? isolateId,
    int limit = 20,
  }) {
    final anchorUs = anchorMs * 1000;
    final clauses = <String>['session_id = ?', 'start_us BETWEEN ? AND ?'];
    final params = <Object?>[
      sessionId,
      (anchorMs - windowMs) * 1000,
      (anchorMs + windowMs) * 1000,
    ];
    if (isolateId != null && isolateId.isNotEmpty) {
      clauses.add('isolate_id = ?');
      params.add(isolateId);
    }
    final rows = _db.select(
      'SELECT * FROM http_requests WHERE ${clauses.join(' AND ')} '
      'ORDER BY ABS(start_us - ?) ASC LIMIT ?',
      [...params, anchorUs, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// Records one tool call. Privacy-safe by construction: [argKeys] are the
  /// parameter NAMES the agent passed, never their values; no URLs / hosts /
  /// bodies / log text are stored.
  void insertToolEvent({
    required int tsMs,
    required String correlationId,
    required String tool,
    required String outcome,
    List<String>? argKeys,
    int? durationMs,
    int? resultBytes,
    int? estimatedTokens,
    String? errorKind,
    bool degraded = false,
  }) {
    _db.execute(
      'INSERT INTO tool_events(ts_ms, correlation_id, tool, outcome, arg_keys, '
      'duration_ms, result_bytes, estimated_tokens, error_kind, degraded) '
      'VALUES (?,?,?,?,?,?,?,?,?,?)',
      [
        tsMs,
        correlationId,
        tool,
        outcome,
        argKeys == null ? null : jsonEncode(argKeys),
        durationMs,
        resultBytes,
        estimatedTokens,
        errorKind,
        degraded ? 1 : 0,
      ],
    );
  }

  int toolEventCount() {
    final r = _db.select('SELECT COUNT(*) AS c FROM tool_events');
    return (r.first['c'] as int?) ?? 0;
  }

  /// Per-(tool, outcome) counts for the `usage` transparency dump.
  List<Map<String, Object?>> toolEventCounts({int? sinceMs}) {
    if (sinceMs == null) {
      return _db
          .select(
            'SELECT tool, outcome, COUNT(*) AS count FROM tool_events '
            'GROUP BY tool, outcome ORDER BY count DESC',
          )
          .map(_rowToMap)
          .toList();
    }
    return _db
        .select(
          'SELECT tool, outcome, COUNT(*) AS count FROM tool_events '
          'WHERE ts_ms >= ? GROUP BY tool, outcome ORDER BY count DESC',
          [sinceMs],
        )
        .map(_rowToMap)
        .toList();
  }

  /// Most-recent raw events for `usage show`.
  List<Map<String, Object?>> recentToolEvents({int? sinceMs, int limit = 50}) {
    if (sinceMs == null) {
      return _db.select('SELECT * FROM tool_events ORDER BY id DESC LIMIT ?', [limit]).map(_rowToMap).toList();
    }
    return _db
        .select(
          'SELECT * FROM tool_events WHERE ts_ms >= ? ORDER BY id DESC LIMIT ?',
          [sinceMs, limit],
        )
        .map(_rowToMap)
        .toList();
  }

  /// All events (capped), ordered by (correlation_id, id), so the analytics
  /// layer can compute per-tool stats AND consecutive-tool transitions in one
  /// pass (#79 Phase 2, `usage_stats`).
  List<Map<String, Object?>> allToolEvents({int? sinceMs, int limit = 50000}) {
    if (sinceMs == null) {
      return _db
          .select(
            'SELECT correlation_id, tool, outcome, duration_ms, result_bytes, estimated_tokens, error_kind, degraded '
            'FROM tool_events ORDER BY correlation_id, id LIMIT ?',
            [limit],
          )
          .map(_rowToMap)
          .toList();
    }
    return _db
        .select(
          'SELECT correlation_id, tool, outcome, duration_ms, result_bytes, estimated_tokens, error_kind, degraded '
          'FROM tool_events WHERE ts_ms >= ? ORDER BY correlation_id, id LIMIT ?',
          [sinceMs, limit],
        )
        .map(_rowToMap)
        .toList();
  }

  /// Events with `id` strictly greater than [afterId], ordered by
  /// (correlation_id, id) so the rollup builder can compute per-tool stats
  /// AND consecutive-tool transitions in one pass. Carries `id` + `ts_ms`
  /// so the usage shipper (#79 Phase 3) can advance its high-watermark and
  /// stamp the rollup window. Pass `afterId: 0` to read from the start.
  List<Map<String, Object?>> toolEventsAfterId({
    required int afterId,
    int limit = 50000,
  }) {
    return _db
        .select(
          'SELECT id, ts_ms, correlation_id, tool, outcome, duration_ms, '
          'result_bytes, estimated_tokens, error_kind, degraded FROM tool_events WHERE id > ? '
          'ORDER BY correlation_id, id LIMIT ?',
          [afterId, limit],
        )
        .map(_rowToMap)
        .toList();
  }

  /// The highest `tool_events.id`; 0 when the table is empty.
  int maxToolEventId() => (_db.select('SELECT COALESCE(MAX(id), 0) AS m FROM tool_events').first['m'] as int?) ?? 0;

  /// Inserts or merges an alert.
  ///
  /// Dedup happens by [signature]: if a pending (non-drained) alert with
  /// the same `(session_id, signature)` already exists, that row's
  /// `occurrence_count` is incremented, `last_seen_ms` advanced, and
  /// `last_source_id` updated to the new event's source. Severity is
  /// bumped only when the new event is more severe than the existing
  /// row (highest-seen wins).
  ///
  /// If no pending alert with this signature exists, a fresh row is
  /// inserted at `occurrence_count = 1`. Drained rows don't merge — once
  /// the agent has acknowledged a batch, a new occurrence starts a new
  /// row, so the count semantically means "events seen since last drain."
  ///
  /// Returns `true` when a NEW row was inserted, `false` when an existing
  /// row was incremented OR when the legacy
  /// `UNIQUE(session_id, kind, source_id)` constraint deduped a literal
  /// duplicate source event.
  bool insertAlert({
    required int sessionId,
    required String severity,
    required String kind,
    required String title,
    required String signature,
    String? detail,
    String? sourceKind,
    String? sourceId,
    int? tsMs,
  }) {
    final ts = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    final level = normalizeSeverity(severity);

    final existing = _db.select(
      'SELECT id, severity, last_source_id FROM alerts '
      'WHERE session_id = ? AND signature = ? AND drained = 0 LIMIT 1',
      [sessionId, signature],
    );

    if (existing.isNotEmpty) {
      final row = existing.first;
      // Idempotency: the capture writer re-evaluates the same source across
      // ticks (a request re-delivered in-flight → complete). Counting a
      // re-evaluation of the SAME source would inflate occurrence_count,
      // contradicting the detector's "dedupe repeat evaluations of the same
      // source" contract. Only bump for a genuinely NEW source; a repeat of
      // the last source just refreshes last_seen_ms.
      final isSameSource = sourceId != null && sourceId == (row['last_source_id'] as String?);
      final existingSeverity = row['severity'] as String;
      final escalated = _severityRank(level) > _severityRank(existingSeverity) ? level : existingSeverity;
      _db.execute(
        'UPDATE alerts SET '
        '  occurrence_count = occurrence_count + ?, '
        '  last_seen_ms = ?, '
        '  last_source_id = ?, '
        '  severity = ? '
        'WHERE id = ?',
        [isSameSource ? 0 : 1, ts, sourceId, escalated, row['id']],
      );
      return false;
    }

    // `critical` is for the first crash of a session; every later crash
    // signature is an error. 280 "critical" rows in one report devalued
    // the word for hours.
    var effectiveSeverity = level;
    if (level == 'critical' && kind == 'flutter_error') {
      final prior = _db.select(
        'SELECT 1 FROM alerts WHERE session_id = ? AND kind = ? LIMIT 1',
        [sessionId, kind],
      );
      if (prior.isNotEmpty) effectiveSeverity = 'error';
    }

    try {
      _db.execute(
        'INSERT INTO alerts(session_id, ts_ms, severity, kind, title, '
        'detail, source_kind, source_id, signature, occurrence_count, '
        'last_seen_ms, last_source_id) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)',
        [sessionId, ts, effectiveSeverity, kind, title, detail, sourceKind, sourceId, signature, ts, sourceId],
      );
      return true;
    } on sql.SqliteException catch (e) {
      if (e.extendedResultCode == 2067) return false;
      rethrow;
    }
  }

  /// Occurrences of [kind] alerts in [sessionId] whose title mentions [host]
  /// since [sinceMs] — the "5xx storm" test.
  int recentAlertOccurrences({
    required int sessionId,
    required String kind,
    required String host,
    required int sinceMs,
  }) {
    final rows = _db.select(
      'SELECT COALESCE(SUM(occurrence_count), 0) AS n FROM alerts '
      'WHERE session_id = ? AND kind = ? AND last_seen_ms >= ? AND title LIKE ?',
      [sessionId, kind, sinceMs, '%$host%'],
    );
    return rows.first['n'] as int;
  }

  /// Keeps at most [maxPerSession] pending alerts per session, dropping the
  /// oldest-seen beyond that. Returns how many were deleted.
  int capPendingAlerts({int maxPerSession = 200}) {
    final over = _db.select(
      'SELECT session_id, COUNT(*) AS n FROM alerts WHERE drained = 0 '
      'GROUP BY session_id HAVING n > ?',
      [maxPerSession],
    );
    var deleted = 0;
    for (final row in over) {
      final sid = row['session_id'] as int;
      final excess = (row['n'] as int) - maxPerSession;
      _db.execute(
        'DELETE FROM alerts WHERE id IN ('
        '  SELECT id FROM alerts WHERE session_id = ? AND drained = 0 '
        '  ORDER BY last_seen_ms ASC, id ASC LIMIT ?)',
        [sid, excess],
      );
      deleted += excess;
    }
    return deleted;
  }

  /// Sum of `occurrence_count` across pending alerts matching the filter.
  /// Differs from [pendingAlertCount] which returns DISTINCT-row count —
  /// `pendingAlertEventCount` reflects raw event volume.
  int pendingAlertEventCount({int? sessionId, String? severityMin}) {
    final clauses = <String>['drained=0'];
    final params = <Object?>[];
    if (sessionId != null) {
      clauses.add('session_id = ?');
      params.add(sessionId);
    }
    if (severityMin != null) {
      final rank = _severityRank(severityMin);
      clauses.add(_severityRankSql('severity', '>=', rank));
    }
    final rows = _db.select(
      'SELECT COALESCE(SUM(occurrence_count), 0) AS n FROM alerts '
      'WHERE ${clauses.join(' AND ')}',
      params,
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  List<Map<String, Object?>> peekAlerts({
    int? sessionId,
    String? severityMin,
    int limit = 20,
  }) {
    return _selectAlerts(
      sessionId: sessionId,
      severityMin: severityMin,
      limit: limit,
      undrainedOnly: true,
    );
  }

  List<Map<String, Object?>> drainAlerts({
    int? sessionId,
    String? severityMin,
    int limit = 50,
  }) {
    final rows = _selectAlerts(
      sessionId: sessionId,
      severityMin: severityMin,
      limit: limit,
      undrainedOnly: true,
    );
    if (rows.isEmpty) return rows;
    final ids = rows.map((r) => r['id'] as int).toList();
    final placeholders = List.filled(ids.length, '?').join(',');
    _db.execute('UPDATE alerts SET drained=1 WHERE id IN ($placeholders)', ids);
    return rows;
  }

  int pendingAlertCount({int? sessionId, String? severityMin}) {
    final clauses = <String>['drained=0'];
    final params = <Object?>[];
    if (sessionId != null) {
      clauses.add('session_id = ?');
      params.add(sessionId);
    }
    if (severityMin != null) {
      final rank = _severityRank(severityMin);
      clauses.add(_severityRankSql('severity', '>=', rank));
    }
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM alerts WHERE ${clauses.join(' AND ')}',
      params,
    );
    return rows.first['n'] as int;
  }

  List<Map<String, Object?>> _selectAlerts({
    int? sessionId,
    String? severityMin,
    int limit = 50,
    bool undrainedOnly = true,
  }) {
    final clauses = <String>[];
    final params = <Object?>[];
    if (undrainedOnly) clauses.add('drained=0');
    if (sessionId != null) {
      clauses.add('session_id = ?');
      params.add(sessionId);
    }
    if (severityMin != null) {
      final rank = _severityRank(severityMin);
      clauses.add(_severityRankSql('severity', '>=', rank));
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    final rows = _db.select(
      'SELECT * FROM alerts $where ORDER BY ts_ms DESC LIMIT ?',
      [...params, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  /// Cross-session lookup for the dedup signature. Returns prior
  /// occurrences of [signature] in OTHER sessions (excluding the current
  /// one), newest-first. Each entry exposes `sessionId`, `startedAtMs`,
  /// `appName`, and the session's `note` so the agent can surface a
  /// "you've seen this before, here's what you wrote about it"
  /// breadcrumb on a new alert.
  ///
  /// [limit] caps the result so a long-running install with a recurring
  /// bug doesn't return a hundred prior occurrences.
  List<Map<String, Object?>> priorOccurrencesForSignature({
    required String signature,
    required int excludeSessionId,
    int limit = 3,
  }) {
    final rows = _db.select(
      'SELECT a.session_id AS session_id, s.started_at AS started_at, '
      '       s.app_name AS app_name, s.note AS note '
      'FROM alerts a '
      'JOIN sessions s ON a.session_id = s.id '
      'WHERE a.signature = ? AND a.session_id != ? '
      'GROUP BY a.session_id '
      'ORDER BY s.started_at DESC '
      'LIMIT ?',
      [signature, excludeSessionId, limit],
    );
    return rows.map(_rowToMap).toList();
  }

  static const List<String> severities = ['info', 'warning', 'error', 'critical'];

  /// [s] trimmed and lowercased; throws [ArgumentError] for an unknown severity.
  static String normalizeSeverity(String s) {
    final n = s.trim().toLowerCase();
    _severityRank(n);
    return n;
  }

  static bool isSeverity(String s) => severities.contains(s.trim().toLowerCase());

  static int _severityRank(String s) {
    switch (s.trim().toLowerCase()) {
      case 'info':
        return 1;
      case 'warning':
        return 2;
      case 'error':
        return 3;
      case 'critical':
        return 4;
      default:
        throw ArgumentError('Unknown severity "$s".');
    }
  }

  static String _severityRankSql(String col, String op, int rank) {
    return '(CASE lower($col) '
        '''WHEN 'critical' THEN 4 '''
        '''WHEN 'error' THEN 3 '''
        '''WHEN 'warning' THEN 2 '''
        '''WHEN 'info' THEN 1 '''
        'ELSE 0 END) $op $rank';
  }

  bool addIgnoredHost(String host, {String? reason}) {
    final before = _db.select('SELECT 1 FROM ignored_hosts WHERE host=?', [host]);
    final isNew = before.isEmpty;
    _db.execute(
      'INSERT OR REPLACE INTO ignored_hosts(host, added_at, reason) VALUES (?,?,?)',
      [host, DateTime.now().millisecondsSinceEpoch, reason],
    );
    return isNew;
  }

  bool removeIgnoredHost(String host) {
    final before = _db.select('SELECT 1 FROM ignored_hosts WHERE host=?', [host]);
    if (before.isEmpty) return false;
    _db.execute('DELETE FROM ignored_hosts WHERE host=?', [host]);
    return true;
  }

  /// Count of already-captured requests for an exact [host] (case-insensitive).
  /// Parameterized — safe for arbitrary host/glob strings. A glob pattern
  /// (e.g. `h/path/*`) matches no literal host, so returns 0, which is correct:
  /// the "already-captured" warning only applies to a whole-host entry.
  int countRequestsForHost(String host) {
    final row = _db.select(
      'SELECT COUNT(*) AS n FROM http_requests WHERE host = ?',
      [host.toLowerCase()],
    ).first;
    return (row['n'] as int?) ?? 0;
  }

  List<Map<String, Object?>> listIgnoredHosts() {
    final rows = _db.select(
      'SELECT host, added_at, reason FROM ignored_hosts ORDER BY host',
    );
    return rows.map(_rowToMap).toList();
  }

  Set<String> ignoredHostSet() {
    final rows = _db.select('SELECT host FROM ignored_hosts');
    return {for (final r in rows) r['host'] as String};
  }

  // ----- Capture allowlist (#64 follow-up): persistent, tool-managed -----

  bool addCaptureAllow(String pattern, {String? reason}) {
    final before = _db.select('SELECT 1 FROM capture_allow WHERE pattern=?', [pattern]);
    final isNew = before.isEmpty;
    _db.execute(
      'INSERT OR REPLACE INTO capture_allow(pattern, added_at, reason) VALUES (?,?,?)',
      [pattern, DateTime.now().millisecondsSinceEpoch, reason],
    );
    return isNew;
  }

  bool removeCaptureAllow(String pattern) {
    final before = _db.select('SELECT 1 FROM capture_allow WHERE pattern=?', [pattern]);
    if (before.isEmpty) return false;
    _db.execute('DELETE FROM capture_allow WHERE pattern=?', [pattern]);
    return true;
  }

  List<Map<String, Object?>> listCaptureAllow() {
    final rows = _db.select(
      'SELECT pattern, added_at, reason FROM capture_allow ORDER BY pattern',
    );
    return rows.map(_rowToMap).toList();
  }

  Set<String> captureAllowSet() {
    final rows = _db.select('SELECT pattern FROM capture_allow');
    return {for (final r in rows) r['pattern'] as String};
  }

  void setSessionNote(int sessionId, String? note) {
    _db.execute('UPDATE sessions SET note=? WHERE id=?', [note, sessionId]);
  }

  /// Indexes a (utf8-decoded) request/response body pair into the FTS table.
  /// Pass `null` for empty bodies. Idempotent on (session_id, vm_id).
  /// D7/F23: the FTS-indexable URL string. Appends the percent-decoded
  /// form when it differs so i18n query params (e.g. ÜMLAUT) match the
  /// human spelling as well as the wire encoding.
  /// The raw URL plus its percent-decoded form, so a search for decoded text still matches.
  static String urlForIndex(String url) {
    try {
      final decoded = Uri.decodeFull(url);
      if (decoded != url) return '$url $decoded';
    } catch (_) {/* malformed escape — index raw only */}
    return url;
  }

  void indexForSearch({
    required int sessionId,
    required String vmId,
    required String url,
    String? requestText,
    String? responseText,
    String? isolateId,
  }) {
    // D7/F23: index the DECODED URL alongside the raw percent-encoded one at
    // this single choke point (covers all three callers: writer first-sight,
    // body-backfill re-index, and the repair pass). Before this, a search for
    // "ÜMLAUT" missed `%C3%9CMLAUT` in the stored URL — invisible i18n.
    final indexedUrl = urlForIndex(url);
    transaction(() => _writeSearchRow(sessionId, vmId, indexedUrl, requestText, responseText, isolateId));
  }

  void _writeSearchRow(
    int sessionId,
    String vmId,
    String indexedUrl,
    String? requestText,
    String? responseText,
    String? isolateId,
  ) {
    final existing = _db.select(
      'SELECT rowid FROM http_search_map WHERE session_id=? AND vm_id=?',
      [sessionId, vmId],
    );
    if (existing.isNotEmpty) {
      final rowid = existing.first['rowid'] as int;
      _db.execute('DELETE FROM http_search WHERE rowid=?', [rowid]);
      _db.execute(
        'INSERT INTO http_search(rowid, url, content_request, content_response) VALUES (?,?,?,?)',
        [rowid, indexedUrl, requestText ?? '', responseText ?? ''],
      );
      _db.execute(
        'UPDATE http_search_map SET isolate_id = COALESCE(?, isolate_id) '
        'WHERE session_id=? AND vm_id=?',
        [isolateId, sessionId, vmId],
      );
      return;
    }
    _db.execute(
      'INSERT INTO http_search(url, content_request, content_response) VALUES (?,?,?)',
      [indexedUrl, requestText ?? '', responseText ?? ''],
    );
    final rowid = _db.lastInsertRowId;
    _db.execute(
      'INSERT INTO http_search_map(rowid, session_id, vm_id, isolate_id) VALUES (?,?,?,?)',
      [rowid, sessionId, vmId, isolateId],
    );
  }

  /// The FTS5 MATCH expression for a phrase search of [query] in the [which] column (request / response / url / any).
  static String ftsMatchExpr(String query, String which) {
    final phrase = '"${query.replaceAll('"', '""')}"';
    return switch (which) {
      'request' => 'content_request:$phrase',
      'response' => 'content_response:$phrase',
      'url' => 'url:$phrase',
      _ => phrase,
    };
  }

  /// Method, URL, host, path, status and timing of [vmIds] in [sessionId], keyed by vm_id.
  Map<String, Map<String, Object?>> requestSummaries(int sessionId, Iterable<String> vmIds) {
    final ids = vmIds.toSet().toList();
    if (ids.isEmpty) return const {};
    final rows = _db.select(
      'SELECT vm_id, method, url, host, path, status_code, start_us, end_us '
      'FROM http_requests WHERE session_id=? AND vm_id IN '
      '(${List.filled(ids.length, '?').join(',')})',
      [sessionId, ...ids],
    );
    return {for (final r in rows) r['vm_id'] as String: _rowToMap(r)};
  }

  List<Map<String, Object?>> searchRequests({
    required String query,
    int? sessionId,
    String which = 'any',
    String? isolateId,
    int limit = 20,
  }) {
    final matchExpr = ftsMatchExpr(query, which);
    const matchClause = 'http_search MATCH ?';
    final params = <Object?>[matchExpr];
    String sessionFilter = '';
    if (sessionId != null) {
      sessionFilter = ' AND m.session_id = ?';
      params.add(sessionId);
    }
    String isolateFilter = '';
    if (isolateId != null && isolateId.isNotEmpty) {
      isolateFilter = ' AND m.isolate_id = ?';
      params.add(isolateId);
    }
    params.add(limit);
    final rows = _db.select(
      '''
      SELECT
        m.session_id AS session_id,
        m.vm_id      AS vm_id,
        r.method     AS method,
        r.url        AS url,
        r.status_code AS status_code,
        snippet(http_search, -1, '«', '»', '…', 12) AS snippet,
        bm25(http_search) AS rank
      FROM http_search
      JOIN http_search_map m ON m.rowid = http_search.rowid
      LEFT JOIN http_requests r
        ON r.session_id = m.session_id AND r.vm_id = m.vm_id
      WHERE $matchClause$sessionFilter$isolateFilter
      ORDER BY rank LIMIT ?
      ''',
      params,
    );
    final shared = _sharedBodyHits(
      matchExpr,
      which,
      columns: 'r.method AS method, r.url AS url, r.status_code AS status_code',
      sessionId: sessionId,
      isolateId: isolateId,
      orderBy: 'hits.rank',
      limit: limit,
      onePerBody: true,
    );
    return _mergeHits(rows, shared, (a, b) => (a['rank'] as num).compareTo(b['rank'] as num), limit);
  }

  /// Matches in bodies stored once, shaped like the `http_search` rows they are merged with.
  List<sql.Row> _sharedBodyHits(
    String matchExpr,
    String which, {
    required String columns,
    int? sessionId,
    String? isolateId,
    required String orderBy,
    required int limit,
    bool onePerBody = false,
  }) {
    if (which == 'url') return const [];
    final side = which == 'request' || which == 'response';
    final phrase = matchExpr.substring(matchExpr.indexOf('"'));
    final copies =
        onePerBody ? ", MAX(r.start_us) AS newest_us, COUNT(DISTINCT h.session_id || ':' || h.vm_id) AS copies" : '';
    final inSession = sessionId == null
        ? ''
        : ' AND rowid IN (SELECT blob_id FROM http_bodies WHERE session_id = ? AND blob_id IS NOT NULL)';
    return _db.select(
      'WITH hits AS MATERIALIZED (SELECT rowid AS blob, '
      "snippet(body_search, 0, '«', '»', '…', 12) AS snippet, bm25(body_search) AS rank "
      'FROM body_search WHERE body_search MATCH ?$inSession) '
      'SELECT h.session_id AS session_id, h.vm_id AS vm_id, $columns, hits.snippet AS snippet, hits.rank AS rank$copies '
      'FROM hits JOIN http_bodies h ON h.blob_id = hits.blob '
      'JOIN http_requests r ON r.session_id = h.session_id AND r.vm_id = h.vm_id '
      'WHERE 1'
      '${sessionId != null ? ' AND h.session_id = ?' : ''}'
      '${isolateId != null && isolateId.isNotEmpty ? ' AND r.isolate_id = ?' : ''}'
      '${side ? ' AND h.which = ?' : ''}'
      '${onePerBody ? ' GROUP BY hits.blob' : ''}'
      ' ORDER BY $orderBy LIMIT ?',
      [
        phrase,
        if (sessionId != null) sessionId,
        if (sessionId != null) sessionId,
        if (isolateId != null && isolateId.isNotEmpty) isolateId,
        if (side) which,
        limit,
      ],
    ).toList();
  }

  List<Map<String, Object?>> _mergeHits(
    Iterable<sql.Row> indexed,
    Iterable<sql.Row> shared,
    int Function(Map<String, Object?>, Map<String, Object?>) order,
    int limit,
  ) {
    final all = [...indexed.map(_rowToMap), ...shared.map(_rowToMap)]..sort(order);
    final seen = <(Object?, Object?)>{};
    return [
      for (final hit in all)
        if (seen.add((hit['session_id'], hit['vm_id']))) hit,
    ].take(limit).toList();
  }

  /// Cross-session FTS5 search used by `network_correlate` (Phase 12).
  ///
  /// For each [sessionIds] entry, runs the same FTS5 match used by
  /// [searchRequests] but capped per-session BEFORE we union the results.
  /// That way one noisy session can't drown the others' matches when the
  /// caller is looking for cross-app correlations (e.g. an originator +
  /// receiver pair). Returns rows grouped by session in the order
  /// [sessionIds] lists them — the tool layer pairs them up.
  ///
  /// [pattern] is phrase-quoted automatically (same convention as
  /// [searchRequests]). [which] picks the FTS column to match against.
  /// [perSessionLimit] is a hard ceiling on rows returned per session.
  List<Map<String, Object?>> correlateAcrossSessions({
    required List<int> sessionIds,
    required String pattern,
    String which = 'any',
    int perSessionLimit = 100,
  }) {
    if (sessionIds.isEmpty) return const [];
    final matchExpr = ftsMatchExpr(pattern, which);
    final out = <Map<String, Object?>>[];
    for (final sid in sessionIds) {
      final rows = _db.select(
        '''
        SELECT
          m.session_id AS session_id,
          m.vm_id      AS vm_id,
          m.isolate_id AS isolate_id,
          r.method     AS method,
          r.url        AS url,
          r.host       AS host,
          r.path       AS path,
          r.status_code AS status_code,
          r.start_us   AS start_us,
          r.end_us     AS end_us,
          snippet(http_search, -1, '«', '»', '…', 12) AS snippet,
          bm25(http_search) AS rank
        FROM http_search
        JOIN http_search_map m ON m.rowid = http_search.rowid
        LEFT JOIN http_requests r
          ON r.session_id = m.session_id AND r.vm_id = m.vm_id
        WHERE http_search MATCH ? AND m.session_id = ?
        ORDER BY r.start_us ASC LIMIT ?
        ''',
        [matchExpr, sid, perSessionLimit],
      );
      final shared = _sharedBodyHits(
        matchExpr,
        which,
        columns: 'r.isolate_id AS isolate_id, r.method AS method, r.url AS url, r.host AS host, '
            'r.path AS path, r.status_code AS status_code, r.start_us AS start_us, r.end_us AS end_us',
        sessionId: sid,
        orderBy: 'r.start_us ASC',
        limit: perSessionLimit,
      );
      out.addAll(_mergeHits(
        rows,
        shared,
        (a, b) => ((a['start_us'] as int?) ?? 0).compareTo((b['start_us'] as int?) ?? 0),
        perSessionLimit,
      ));
    }
    return out;
  }

  /// Deletes a session and (via CASCADE) all its requests, bodies, sockets,
  /// logs, alerts, and FTS index rows.
  /// Alert retention: deletes alerts older than [cutoffMs] (ts_ms) EXCEPT
  /// those belonging to a currently-attached session (protected — a
  /// long-lived live session keeps all its alerts regardless of age).
  /// Returns the number of rows deleted. Used by [AlertRetention] to keep
  /// the pending banner reflecting recent state instead of months of
  /// accumulated noise. No-op contract: cutoff in the past + empty protect
  /// set is fine.
  int expireOldAlerts({
    required int cutoffMs,
    required Set<int> protectedSessionIds,
  }) {
    final where = StringBuffer('ts_ms < ?');
    final params = <Object?>[cutoffMs];
    if (protectedSessionIds.isNotEmpty) {
      final placeholders = List.filled(protectedSessionIds.length, '?').join(',');
      where.write(' AND session_id NOT IN ($placeholders)');
      params.addAll(protectedSessionIds);
    }
    // Count first (DELETE doesn't report affected rows through this driver
    // uniformly), then delete in one statement.
    final n = _db
        .select(
          'SELECT COUNT(*) AS c FROM alerts WHERE $where',
          params,
        )
        .first['c'] as int;
    if (n == 0) return 0;
    _db.execute('DELETE FROM alerts WHERE $where', params);
    return n;
  }

  bool deleteSession(int sessionId) => transaction(() {
        final exists = _db.select('SELECT 1 FROM sessions WHERE id=?', [sessionId]);
        if (exists.isEmpty) return false;
        _db.execute(
          'DELETE FROM http_search WHERE rowid IN (SELECT rowid FROM http_search_map WHERE session_id=?)',
          [sessionId],
        );
        _db.execute('DELETE FROM http_search_map WHERE session_id=?', [sessionId]);
        _db.execute('DELETE FROM sessions WHERE id=?', [sessionId]);
        return true;
      });

  /// Drops bodies and their indexed text for matching requests, keeping the rows and URLs; [olderThanMs] matches requests of the same session that started before it.
  ({int purged, int textPurged, Set<int> sessions}) purgeBodies({int? sessionId, int? olderThanMs}) => transaction(() {
        final (where, params, _) = _bodyPurgeWhere(sessionId, olderThanMs);
        final withBodies = _db.select('SELECT DISTINCT session_id, vm_id, which FROM http_bodies$where', params);
        final textOnly = _indexedTextWithoutBody(sessionId, olderThanMs);
        final before = _db.select('SELECT COUNT(*) AS n FROM http_bodies$where', params).first['n'] as int;
        _db.execute('DELETE FROM http_bodies$where', params);
        final targets = <(int, String), Set<String>>{};
        for (final t in withBodies) {
          targets.putIfAbsent((t['session_id'] as int, t['vm_id'] as String), () => {}).add(t['which'] as String);
        }
        for (final t in textOnly) {
          targets.putIfAbsent((t['session_id'] as int, t['vm_id'] as String), () => {}).addAll([
            if (t['has_request'] == 1) 'request',
            if (t['has_response'] == 1) 'response',
          ]);
        }
        _forgetBodies(targets, purgedBody);
        collectOrphanBlobs();
        _db.execute('DELETE FROM http_search WHERE rowid NOT IN (SELECT rowid FROM http_search_map)');
        return (
          purged: before,
          textPurged: textOnly.length,
          sessions: {for (final (sid, _) in targets.keys) sid},
        );
      });

  /// How many requests matching the purge filters have indexed text for a side whose body is not stored.
  int countPurgeableText({int? sessionId, int? olderThanMs}) => _indexedTextWithoutBody(sessionId, olderThanMs).length;

  sql.ResultSet _indexedTextWithoutBody(int? sessionId, int? olderThanMs) {
    final params = <Object?>[];
    final filters = StringBuffer();
    if (sessionId != null) {
      filters.write(' AND m.session_id = ?');
      params.add(sessionId);
    }
    if (olderThanMs != null) {
      filters.write(' AND EXISTS (SELECT 1 FROM http_requests r '
          'WHERE r.session_id = m.session_id AND r.vm_id = m.vm_id AND r.start_us < ?)');
      params.add(olderThanMs * 1000);
    }
    String leftover(String which) => "(s.content_$which <> '' AND NOT EXISTS (SELECT 1 FROM http_bodies b "
        "WHERE b.session_id = m.session_id AND b.vm_id = m.vm_id AND b.which = '$which'))";
    return _db.select(
      'SELECT m.session_id AS session_id, m.vm_id AS vm_id, ${leftover('request')} AS has_request, '
      '${leftover('response')} AS has_response '
      'FROM http_search_map m JOIN http_search s ON s.rowid = m.rowid '
      'WHERE (${leftover('request')} OR ${leftover('response')})$filters',
      params,
    );
  }

  /// Records that the given sides of each request were removed for [reason] and blanks that indexed text, keeping the URL.
  void _forgetBodies(Map<(int, String), Set<String>> requests, int reason) {
    for (final MapEntry(key: (sid, vmId), value: sides) in requests.entries) {
      for (final which in const ['request', 'response']) {
        if (sides.contains(which)) continue;
        final bodiless = which == 'response' ? " OR method='HEAD' OR status_code IN (204, 304)" : '';
        _db.execute(
          'UPDATE http_requests SET ${removedColumn(which)}=$noBody WHERE session_id=? AND vm_id=? '
          'AND ${removedColumn(which)}=0 AND bodies_fetched=1 AND end_us IS NOT NULL '
          'AND (COALESCE(${which}_size, 0) <= 0$bodiless) AND NOT EXISTS '
          '(SELECT 1 FROM http_bodies h WHERE h.session_id=http_requests.session_id '
          'AND h.vm_id=http_requests.vm_id AND h.which=?)',
          [sid, vmId, which],
        );
      }
      _db.execute('UPDATE http_requests SET bodies_fetched=0 WHERE session_id=? AND vm_id=?', [sid, vmId]);
      for (final which in sides) {
        _db.execute(
          'UPDATE http_requests SET ${removedColumn(which)}=? WHERE session_id=? AND vm_id=?',
          [reason, sid, vmId],
        );
        _blankIndexedText(sid, vmId, which);
      }
    }
  }

  void _blankIndexedText(int sessionId, String vmId, String which) {
    final column = which == 'request' ? 'content_request' : 'content_response';
    _db.execute(
      "UPDATE http_search SET $column='' WHERE $column <> '' AND rowid IN "
      '(SELECT rowid FROM http_search_map WHERE session_id=? AND vm_id=?)',
      [sessionId, vmId],
    );
  }

  /// Dry-run count + total bytes for [purgeBodies] with the same filters.
  /// Returns `{rowCount, totalBytes}`.
  Map<String, int> countPurgeableBodies({int? sessionId, int? olderThanMs}) {
    final (where, params, _) = _bodyPurgeWhere(sessionId, olderThanMs);
    final row = _db
        .select(
          'SELECT COUNT(*) AS n, COALESCE(SUM(CASE WHEN blob_id IS NULL THEN size END), 0) AS bytes '
          'FROM http_bodies$where',
          params,
        )
        .first;
    final matching = where.isEmpty ? '1' : where.substring(' WHERE '.length);
    final shared = _db.select(
      'SELECT COALESCE(SUM(size), 0) AS bytes FROM body_blobs '
      'WHERE id IN (SELECT blob_id FROM http_bodies$where) '
      'AND id NOT IN (SELECT blob_id FROM http_bodies WHERE blob_id IS NOT NULL AND NOT ($matching))',
      [...params, ...params],
    ).first;
    return {
      'rowCount': row['n'] as int,
      'totalBytes': (row['bytes'] as int) + (shared['bytes'] as int),
    };
  }

  (String, List<Object?>, bool) _bodyPurgeWhere(int? sessionId, int? olderThanMs) {
    final clauses = <String>[];
    final params = <Object?>[];
    if (sessionId != null) {
      clauses.add('session_id = ?');
      params.add(sessionId);
    }
    if (olderThanMs != null) {
      clauses.add('EXISTS (SELECT 1 FROM http_requests r '
          'WHERE r.session_id = http_bodies.session_id '
          'AND r.vm_id = http_bodies.vm_id AND r.start_us < ?)');
      params.add(olderThanMs * 1000);
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    return (where, params, clauses.isNotEmpty);
  }

  /// Removes alerts matching the filters. Returns the count deleted.
  int clearAlerts({int? sessionId, String? severityMin, bool drainedOnly = false}) {
    final clauses = <String>[];
    final params = <Object?>[];
    if (sessionId != null) {
      clauses.add('session_id = ?');
      params.add(sessionId);
    }
    if (drainedOnly) clauses.add('drained = 1');
    if (severityMin != null) {
      final rank = _severityRank(severityMin);
      clauses.add(_severityRankSql('severity', '>=', rank));
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    final before = _db.select('SELECT COUNT(*) AS n FROM alerts$where', params).first['n'] as int;
    if (before == 0) return 0;
    _db.execute('DELETE FROM alerts$where', params);
    return before;
  }

  /// File + table statistics. The file size comes from `PRAGMA page_count *
  /// page_size`; SQLite has no `dbinfo()` accessible from FFI.
  Map<String, Object?> stats() {
    final tables = [
      'sessions',
      'http_requests',
      'http_bodies',
      'body_blobs',
      'socket_events',
      'websocket_connections',
      'websocket_messages',
      'log_records',
      'alerts',
      'http_search_map',
      'ignored_hosts',
      'redacted_headers',
      'alert_patterns',
    ];
    final counts = <String, int>{};
    for (final t in tables) {
      try {
        counts[t] = _db.select('SELECT COUNT(*) AS n FROM $t').first['n'] as int;
      } catch (_) {
        counts[t] = -1;
      }
    }
    final pageCount = _db.select('PRAGMA page_count').first['page_count'] as int;
    final pageSize = _db.select('PRAGMA page_size').first['page_size'] as int;
    final journalMode = _db.select('PRAGMA journal_mode').first['journal_mode'];
    final fileBytes = pageCount * pageSize;
    int sum(String sql) => _db.select(sql).first.values.first as int? ?? 0;
    final inlineBytes = sum('SELECT COALESCE(SUM(size),0) FROM http_bodies WHERE blob_id IS NULL');
    final bodiesBytes = inlineBytes + sum('SELECT COALESCE(SUM(size),0) FROM body_blobs');
    final logsBytes = sum('SELECT COALESCE(SUM($_logRowBytes),0) FROM log_records');
    final headerBytes = sum('SELECT COALESCE(SUM(COALESCE(LENGTH(url),0) + COALESCE(LENGTH(request_headers_json),0) '
        '+ COALESCE(LENGTH(response_headers_json),0)),0) FROM http_requests');
    final freeBytes = _pragmaInt('freelist_count') * pageSize;
    final undrainedAlerts = _db.select('SELECT COUNT(*) AS n FROM alerts WHERE drained=0').first['n'] as int;
    return {
      'rowCounts': counts,
      'sizeBytes': fileBytes,
      'sizeMb': (fileBytes / (1024 * 1024)).toStringAsFixed(2),
      'bodiesBytes': bodiesBytes,
      'bodiesMb': (bodiesBytes / (1024 * 1024)).toStringAsFixed(2),
      'sizeByKind': {
        'bodies': bodiesBytes,
        'logs': logsBytes,
        'urlsAndHeaders': headerBytes,
        'free': freeBytes,
        'indexesAndOther': fileBytes - bodiesBytes - logsBytes - headerBytes - freeBytes,
      },
      'bodyStorage': {
        'rows': counts['http_bodies'],
        'distinctBodies': (counts['body_blobs'] ?? 0) + sum('SELECT COUNT(*) FROM http_bodies WHERE blob_id IS NULL'),
      },
      'pageSize': pageSize,
      'pageCount': pageCount,
      'journalMode': journalMode,
      'pendingAlerts': undrainedAlerts,
    };
  }

  void vacuum() {
    _db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    final tempStore = _db.select('PRAGMA temp_store').first['temp_store'] as int;
    // The bundled SQLite defaults temp files to memory, which would hold a whole copy of the DB in RAM.
    if (!CapturesDatabase.instance.isEphemeral) _db.execute('PRAGMA temp_store = FILE');
    try {
      _db.execute('VACUUM');
    } finally {
      _db.execute('PRAGMA temp_store = $tempStore');
    }
    _db.execute('PRAGMA optimize');
  }

  // ----- Rolling-cap eviction primitives (issue #58) -----

  /// Current on-disk size of the DB file in bytes (page_count * page_size).
  /// Cheap enough to poll from the capture watchdog.
  int dbSizeBytes() => _pragmaInt('page_count') * _pragmaInt('page_size');

  /// Bytes in pages that hold data, leaving out free pages a VACUUM would give back.
  int dbUsedBytes() => (_pragmaInt('page_count') - _pragmaInt('freelist_count')) * _pragmaInt('page_size');

  int _pragmaInt(String name) => _db.select('PRAGMA $name').first[name] as int;

  /// Stored bytes of all bodies and of the ones no protected session uses.
  ({int all, int history}) storedBodyBytes(Set<int> protectedSessionIds) {
    final units = <Object, (int, bool)>{};
    for (final ref in _bodyRefs()) {
      final key = ref.blobId ?? (ref.rowid,);
      final pinned = (units[key]?.$2 ?? false) || protectedSessionIds.contains(ref.sessionId);
      units[key] = (ref.size, pinned);
    }
    return (
      all: units.values.fold(0, (sum, unit) => sum + unit.$1),
      history: units.values.fold(0, (sum, unit) => sum + (unit.$2 ? 0 : unit.$1)),
    );
  }

  /// Estimated bytes of request, socket and session rows, per session.
  Map<int, int> metadataBytesBySession() => {
        for (final r in _db.select(
          'SELECT sid, SUM(n) AS n FROM ('
          'SELECT session_id AS sid, 300 + COALESCE(LENGTH(url), 0) + COALESCE(LENGTH(request_headers_json), 0) '
          '+ COALESCE(LENGTH(response_headers_json), 0) AS n FROM http_requests '
          'UNION ALL SELECT session_id, 150 FROM socket_events '
          'UNION ALL SELECT session_id, 100 FROM websocket_messages '
          'UNION ALL SELECT id, 200 FROM sessions) GROUP BY sid',
        ))
          r['sid'] as int: r['n'] as int,
      };

  /// Bytes in use per kind; bodies are what is left after logs and metadata, so their search indexes count as bodies.
  ({int bodies, int logs, int metadata}) usedByKind() {
    final logs = evictableLogSize().bytes;
    final metadata = metadataBytesBySession().values.fold(0, (sum, n) => sum + n);
    return (bodies: math.max(0, dbUsedBytes() - logs - metadata), logs: logs, metadata: metadata);
  }

  /// Bytes of log text outside [protectedSessionIds] and the rows holding it.
  ({int bytes, int rows}) evictableLogSize({Set<int> protectedSessionIds = const {}}) {
    final notIn = _notInClause('session_id', protectedSessionIds);
    final row = _db
        .select('SELECT COALESCE(SUM($_logRowBytes), 0) AS bytes, COUNT(*) AS n FROM log_records'
            '${notIn.isEmpty ? '' : ' WHERE $notIn'}')
        .first;
    return (bytes: row['bytes'] as int, rows: row['n'] as int);
  }

  static const String _logRowBytes =
      '150 + COALESCE(LENGTH(CAST(message AS BLOB)), 0) + COALESCE(LENGTH(CAST(error AS BLOB)), 0) '
      '+ COALESCE(LENGTH(CAST(stack_trace AS BLOB)), 0) + 2 * COALESCE(LENGTH(dedup_key), 0)';

  List<BodyRef> _bodyRefs() => [
        for (final r in _db.select(
          'SELECT h.rowid AS rid, h.session_id AS sid, h.vm_id AS vid, h.which AS which, h.blob_id AS blob, '
          'COALESCE(b.size, h.size, 0) AS size, COALESCE(q.start_us, 0) AS start_us, q.method, q.host, q.path '
          'FROM http_bodies h JOIN http_requests q ON q.session_id=h.session_id AND q.vm_id=h.vm_id '
          'LEFT JOIN body_blobs b ON b.id=h.blob_id '
          'UNION ALL ${_indexOnlySql('request', 1)} UNION ALL ${_indexOnlySql('response', 2)}',
        ))
          (
            rowid: r['rid'] as int,
            sessionId: r['sid'] as int,
            vmId: r['vid'] as String,
            which: r['which'] as String,
            blobId: r['blob'] as int?,
            size: r['size'] as int,
            startUs: r['start_us'] as int,
            endpoint: '${r['method']} ${r['host']}${pathTemplate((r['path'] as String?) ?? '')}',
          ),
      ];

  /// Indexed text of one side that no body row holds, shaped like a body ref with a negative rowid.
  static String _indexOnlySql(String which, int side) =>
      "SELECT -(m.rowid * 4 + $side), m.session_id, m.vm_id, '$which', NULL, "
      'LENGTH(CAST(s.content_$which AS BLOB)), COALESCE(q.start_us, 0), q.method, q.host, q.path '
      'FROM http_search_map m CROSS JOIN http_search s ON s.rowid=m.rowid '
      'JOIN http_requests q ON q.session_id=m.session_id AND q.vm_id=m.vm_id '
      "WHERE s.content_$which <> '' AND NOT EXISTS (SELECT 1 FROM http_bodies h "
      "WHERE h.session_id=m.session_id AND h.vm_id=m.vm_id AND h.which='$which')";

  /// Removes at least [targetBytes] of bodies as [pickEvictions] chooses them, keeping the request rows.
  ({int dropped, int bytesFreed, Set<int> sessions}) evictOldestBodies({
    required int targetBytes,
    Set<int> protectedSessionIds = const {},
  }) {
    if (targetBytes <= 0) return (dropped: 0, bytesFreed: 0, sessions: const <int>{});
    return transaction(() {
      final refs = _bodyRefs();
      final units = pickEvictions(evictableBodies(refs, protectedSessionIds), targetBytes);
      final missing = targetBytes - units.fold<int>(0, (sum, unit) => sum + unit.size);
      if (missing > 0) {
        final picked = {
          for (final unit in units)
            for (final ref in unit.refs) ref.rowid
        };
        final rest = refs.where((ref) => !picked.contains(ref.rowid));
        units.addAll(pickEvictions(evictableBodies(rest, protectedSessionIds, keep: 0), missing));
      }
      final lost = <(int, String), Set<String>>{};
      var dropped = 0;
      final delete = _db.prepare('DELETE FROM http_bodies WHERE rowid=?');
      try {
        for (final unit in units) {
          for (final ref in unit.refs) {
            delete.execute([ref.rowid]);
            lost.putIfAbsent((ref.sessionId, ref.vmId), () => {}).add(ref.which);
            dropped++;
          }
        }
      } finally {
        delete.close();
      }
      _forgetBodies(lost, evictedBody);
      return (
        dropped: dropped,
        bytesFreed: units.fold(0, (sum, unit) => sum + unit.size),
        sessions: {for (final (sid, _) in lost.keys) sid},
      );
    });
  }

  /// Deletes up to [maxRows] of the oldest `log_records` (by `timestamp_ms`)
  /// across all sessions except [protectedSessionIds]. Returns the count.
  int evictOldestLogs({
    required int maxRows,
    Set<int> protectedSessionIds = const {},
  }) {
    if (maxRows <= 0) return 0;
    final notIn = _notInClause('session_id', protectedSessionIds);
    final before = _db.select('SELECT COUNT(*) AS n FROM log_records').first['n'] as int;
    _db.execute(
      'DELETE FROM log_records WHERE id IN ('
      '  SELECT id FROM log_records '
      '  ${notIn.isEmpty ? '' : 'WHERE $notIn '}'
      '  ORDER BY timestamp_ms ASC LIMIT ?'
      ')',
      [maxRows],
    );
    final after = _db.select('SELECT COUNT(*) AS n FROM log_records').first['n'] as int;
    return before - after;
  }

  /// Session ids ordered oldest-first (by `started_at`), excluding
  /// [protectedSessionIds]. For whole-session eviction when bodies + logs
  /// were not enough.
  List<int> sessionIdsOldestFirst({Set<int> protectedSessionIds = const {}}) {
    final notIn = _notInClause('id', protectedSessionIds);
    final rows = _db.select(
      'SELECT id FROM sessions '
      '${notIn.isEmpty ? '' : 'WHERE $notIn '}'
      'ORDER BY started_at ASC, id ASC',
    );
    return [for (final r in rows) r['id'] as int];
  }

  /// Millis-since-epoch of the oldest retained request (min `start_us`), or
  /// null when no requests remain. Reported as `oldestRetainedMs`.
  int? oldestRetainedRequestMs() {
    final row = _db.select('SELECT MIN(start_us) AS m FROM http_requests').first;
    final us = row['m'] as int?;
    return us == null ? null : us ~/ 1000;
  }

  String _notInClause(String column, Set<int> ids) {
    if (ids.isEmpty) return '';
    return '$column NOT IN (${ids.join(',')})';
  }

  bool addRedactedHeader(String name, {String? reason}) {
    _redactedCache = null;
    final norm = name.trim().toLowerCase();
    if (norm.isEmpty) throw ArgumentError('header name cannot be empty');
    final before = _db.select('SELECT 1 FROM redacted_headers WHERE name=?', [norm]);
    final isNew = before.isEmpty;
    _db.execute(
      'INSERT OR REPLACE INTO redacted_headers(name, added_at, reason) VALUES (?,?,?)',
      [norm, DateTime.now().millisecondsSinceEpoch, reason],
    );
    return isNew;
  }

  bool removeRedactedHeader(String name) {
    _redactedCache = null;
    final norm = name.trim().toLowerCase();
    final before = _db.select('SELECT 1 FROM redacted_headers WHERE name=?', [norm]);
    if (before.isEmpty) return false;
    _db.execute('DELETE FROM redacted_headers WHERE name=?', [norm]);
    return true;
  }

  List<Map<String, Object?>> listRedactedHeaders() {
    final rows = _db.select(
      'SELECT name, added_at, reason FROM redacted_headers ORDER BY name',
    );
    return rows.map(_rowToMap).toList();
  }

  static const List<String> builtInRedactedHeaders = [
    'authorization',
    'cookie',
    'proxy-authorization',
    'set-cookie',
    'x-api-key',
    'x-auth-token',
  ];

  static ({Set<String> names, DateTime at})? _redactedCache;

  /// [redactedHeaderSet], re-read at most every 30 s so the capture path does not query it per request.
  Set<String> _cachedRedactedHeaderSet() {
    final cached = _redactedCache;
    if (cached != null && DateTime.now().difference(cached.at) < const Duration(seconds: 30)) {
      return cached.names;
    }
    final names = redactedHeaderSet();
    _redactedCache = (names: names, at: DateTime.now());
    return names;
  }

  /// Returns the lowercase set of header names that should be redacted.
  /// Always includes the built-in defaults.
  Set<String> redactedHeaderSet() {
    final extra = _db.select('SELECT name FROM redacted_headers');
    return {
      ...builtInRedactedHeaders,
      ...extra.map((r) => r['name'] as String),
    };
  }

  int addAlertPattern({
    required String kind,
    required String regex,
    required String severity,
    String? label,
  }) {
    if (kind.trim().isEmpty || regex.trim().isEmpty) {
      throw ArgumentError('kind and regex are required');
    }
    final normalized = normalizeSeverity(severity);
    RegExp(regex, multiLine: true);
    _db.execute(
      'INSERT INTO alert_patterns(kind, regex, severity, label, added_at) VALUES (?,?,?,?,?)',
      [kind.trim(), regex, normalized, label, DateTime.now().millisecondsSinceEpoch],
    );
    return _db.lastInsertRowId;
  }

  bool removeAlertPattern(int id) {
    final before = _db.select('SELECT 1 FROM alert_patterns WHERE id=?', [id]);
    if (before.isEmpty) return false;
    _db.execute('DELETE FROM alert_patterns WHERE id=?', [id]);
    return true;
  }

  List<Map<String, Object?>> listAlertPatterns() {
    final rows = _db.select('SELECT id, kind, regex, severity, label, added_at FROM alert_patterns ORDER BY id');
    return rows.map(_rowToMap).toList();
  }

  /// Read-only SQL escape hatch. Caps row count, per-cell length, and BLOB
  /// values get summarized as `{type:'blob', size:N}` so a `SELECT * FROM
  /// http_bodies` doesn't dump megabytes back through MCP.
  List<Map<String, Object?>> rawSelect(
    String sql, {
    int rowCap = 500,
    int cellMaxChars = 2048,
  }) {
    final trimmed = sql.trim().replaceAll(RegExp(r';+\s*$'), '');
    final upper = trimmed.toUpperCase();
    if (!upper.startsWith('SELECT') && !upper.startsWith('WITH ')) {
      throw ArgumentError('Only SELECT/WITH statements are allowed.');
    }
    if (trimmed.contains(';')) {
      throw ArgumentError('Multiple statements are not allowed.');
    }
    final result = _db.select('SELECT * FROM ($trimmed) LIMIT $rowCap');
    final secretNames = redactedHeaderSet();
    return result.map((r) => _capRow(r, cellMaxChars, secretNames)).toList();
  }

  /// Masks a header map's secret values, even under an aliased column, and token or password patterns in any text.
  static String _redactCell(String v, Set<String> secretNames) {
    if (v.startsWith('{')) {
      try {
        final decoded = jsonDecode(v);
        if (decoded is Map<String, dynamic>) {
          v = jsonEncode(redactHeaderValues(decoded, secretNames));
        }
      } on FormatException {
        // Not JSON; pattern masking below still applies.
      }
    }
    return redactSecrets(v);
  }

  Map<String, Object?> _capRow(sql.Row r, int cellMaxChars, Set<String> secretNames) {
    final out = <String, Object?>{};
    for (final k in r.keys) {
      var v = r[k];
      if (v is String) v = _redactCell(v, secretNames);
      if (v is List<int> || v is Uint8List) {
        final len = (v as List<int>).length;
        out[k] = {'type': 'blob', 'size': len};
      } else if (v is String && v.length > cellMaxChars) {
        out[k] = {
          'value': v.substring(0, cellMaxChars),
          'truncated': true,
          'totalLength': v.length,
        };
      } else {
        out[k] = v;
      }
    }
    return out;
  }

  /// Table name -> column names for the user-facing capture tables. Returned
  /// inline on a network_query SQL error so the agent can fix its query on the
  /// next call instead of guessing or looping. Excludes sqlite internals and
  /// FTS shadow tables.
  Map<String, List<String>> schemaDigest() {
    const hidden = {
      'http_search',
      '_meta',
    };
    final out = <String, List<String>>{};
    final tables = _db.select(
      "SELECT name FROM sqlite_schema WHERE type='table' "
      "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '%_fts%' "
      "AND name NOT LIKE 'http_search_%' ORDER BY name",
    );
    for (final t in tables) {
      final name = t['name'] as String?;
      if (name == null || hidden.contains(name)) continue;
      final cols = _db.select('PRAGMA table_info($name)');
      out[name] = [for (final c in cols) c['name'] as String];
    }
    return out;
  }

  /// Distinct request hosts captured in [sessionId], busiest first. Returned
  /// inline when network_search finds nothing, so the agent can pick a real
  /// term instead of retrying blind.
  List<String> distinctHosts(int sessionId, {int limit = 15}) {
    final rows = _db.select(
      'SELECT host, COUNT(*) AS n FROM http_requests '
      'WHERE session_id=? AND host IS NOT NULL AND host != \'\' '
      'GROUP BY host ORDER BY n DESC LIMIT ?',
      [sessionId, limit],
    );
    return [for (final r in rows) r['host'] as String];
  }

  /// Distinct request hosts captured in any session, busiest first.
  List<String> capturedHosts({int limit = 500}) {
    final rows = _db.select(
      'SELECT host, COUNT(*) AS n FROM http_requests '
      'WHERE host IS NOT NULL AND host != \'\' GROUP BY host ORDER BY n DESC LIMIT ?',
      [limit],
    );
    return [for (final r in rows) r['host'] as String];
  }

  /// Distinct request paths in [sessionId], most frequent first.
  List<String> distinctPaths(int sessionId, {int limit = 300}) {
    final rows = _db.select(
      'SELECT path, COUNT(*) AS n FROM http_requests '
      'WHERE session_id=? AND path IS NOT NULL AND path != \'\' '
      'GROUP BY path ORDER BY n DESC LIMIT ?',
      [sessionId, limit],
    );
    return [for (final r in rows) r['path'] as String];
  }

  /// Number of requests in [sessionId] whose bodies are indexed for full-text
  /// search. Lets network_search tell "nothing indexed yet" (writer still
  /// backfilling) apart from "your term did not match".
  int searchIndexSize(int sessionId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM http_search_map WHERE session_id=?',
      [sessionId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Total captured requests in [sessionId]. Paired with [searchIndexSize]
  /// so network_search can report index COVERAGE honestly instead of
  /// asserting "the capture is indexed" while rows are missing (RC2).
  int httpRequestCount(int sessionId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM http_requests WHERE session_id=?',
      [sessionId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// RC2 repair pass: FTS rows used to be written only by the body
  /// backfill's has-body branch, so requests that were in-flight at first
  /// sight (slow, redirected, upgraded) or whose bodies were empty /
  /// gave up were NEVER indexed — ~14% of historical rows. Indexes every
  /// http_requests row missing from http_search_map: URL always, plus any
  /// stored textish bodies. Idempotent; returns the number repaired.
  int repairSearchIndex({int limit = 50000}) {
    final missing = _db.select(
      'SELECT r.session_id, r.vm_id, r.isolate_id, r.url, r.content_type, '
      'r.request_headers_json, r.response_headers_json '
      'FROM http_requests r '
      'LEFT JOIN http_search_map m '
      '  ON m.session_id = r.session_id AND m.vm_id = r.vm_id '
      'WHERE m.rowid IS NULL LIMIT ?',
      [limit],
    );
    if (missing.isEmpty) return 0;
    _db.execute('BEGIN');
    try {
      for (final row in missing) {
        final sid = row['session_id'] as int;
        final vmId = row['vm_id'] as String;
        String? requestText;
        String? responseText;
        for (final b in bodyRows(sid, vmId).where((b) => b['shared'] != 1)) {
          final text = searchableText(
            b['bytes'] as Uint8List?,
            storedContentType(_rowToMap(row), b['which'] as String),
          );
          if (text == null) continue;
          if (b['which'] == 'request') {
            requestText = text;
          } else {
            responseText = text;
          }
        }
        indexForSearch(
          sessionId: sid,
          vmId: vmId,
          isolateId: row['isolate_id'] as String?,
          url: (row['url'] as String?) ?? '',
          requestText: requestText,
          responseText: responseText,
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return missing.length;
  }

  Map<String, Object?> _rowToMap(sql.Row r) {
    return {for (final k in r.keys) k: r[k]};
  }

  String? _firstHeader(Map<String, dynamic>? headers, String name) {
    if (headers == null) return null;
    final target = name.toLowerCase();
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == target) {
        final v = e.value;
        if (v is List && v.isNotEmpty) return v.first.toString();
        return v?.toString();
      }
    }
    return null;
  }
}

/// Of the pids in [attachedAt] (pid to when it attached, epoch ms), those still held by the process that attached: running and started before the attach, since a reused pid starts later. One `ps` scan covers them all (macOS `ps -p` prints nothing when any listed pid is gone). A failed scan counts every pid as alive, so a session another process may still use is never ended on a guess.
Set<int> livePids(Map<int, int> attachedAt) {
  final others = [
    for (final pid in attachedAt.keys)
      if (pid != io.pid) pid
  ];
  final alive = {if (attachedAt.containsKey(io.pid)) io.pid};
  if (others.isEmpty) return alive;
  final String out;
  try {
    out = io.Process.runSync('ps', ['-ax', '-o', 'pid=,etime=']).stdout as String;
  } on Object {
    return {...alive, ...others};
  }
  final wanted = others.toSet();
  final now = DateTime.now().millisecondsSinceEpoch;
  for (final line in out.split('\n')) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length != 2) continue;
    final pid = int.tryParse(parts[0]);
    if (pid == null || !wanted.contains(pid)) continue;
    final elapsed = parseElapsed(parts[1]);
    // etime has one-second resolution.
    if (elapsed == null || now - elapsed.inMilliseconds <= attachedAt[pid]! + 2000) {
      alive.add(pid);
    }
  }
  return alive;
}

/// `ps` etime (`[[dd-]hh:]mm:ss`) as a duration; null when unreadable.
Duration? parseElapsed(String etime) {
  final m = RegExp(r'^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)$').firstMatch(etime.trim());
  if (m == null) return null;
  int n(int g) => int.parse(m.group(g) ?? '0');
  return Duration(days: n(1), hours: n(2), minutes: n(3), seconds: n(4));
}
