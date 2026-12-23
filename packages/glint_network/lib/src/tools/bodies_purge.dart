import 'dart:async';

import 'package:dart_mcp/server.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../state/session.dart';
import '../storage/captures_db.dart';
import '../storage/database.dart';
import '../storage/plaintext_index.dart';
import 'error_kind.dart';
import 'result.dart';

final bodiesPurgeTool = Tool(
  name: 'bodies_purge',
  description: 'Drops captured request/response bodies but keeps the request '
      'metadata, to shrink the DB. Scope with sessionId and/or olderThanMs. '
      'Dry-run unless confirm:true.',
  inputSchema: Schema.object(
    properties: {
      'sessionId': Schema.int(description: 'Restrict to a session id.'),
      'olderThanMs': Schema.int(
        description: 'Ms-since-epoch; purge bodies of requests older than this.',
      ),
      'confirm': Schema.bool(
        description: 'Required true to purge; default false (dry-run).',
      ),
    },
  ),
);

FutureOr<CallToolResult> bodiesPurge(CallToolRequest request) async {
  final args = request.arguments ?? const <String, Object?>{};
  final sessionId = args['sessionId'] as int?;
  final olderThanMs = args['olderThanMs'] as int?;
  final confirm = (args['confirm'] as bool?) ?? false;

  if (sessionId == null && olderThanMs == null) {
    return errorResult(
      'Pass at least one of `sessionId` or `olderThanMs` — refusing to purge every body in the DB.',
      kind: ErrorKind.badArgument,
      extra: const {
        'nextSteps': [
          'session_list — find sessionId(s) worth purging',
          'bodies_purge sessionId:<n> — purge one session',
          'bodies_purge olderThanMs:<epoch_ms> confirm:true — purge across sessions older than a date',
        ],
      },
    );
  }

  try {
    final dao = CapturesDao();
    final counts = dao.countPurgeableBodies(sessionId: sessionId, olderThanMs: olderThanMs);
    final rowCount = counts['rowCount'] ?? 0;
    final totalBytes = counts['totalBytes'] ?? 0;
    final totalMb = (totalBytes / (1024 * 1024)).toStringAsFixed(2);
    final textOnly = dao.countPurgeableText(sessionId: sessionId, olderThanMs: olderThanMs);
    final backups = CapturesDatabase.instance.backupsHolding(sessionId: sessionId, olderThanMs: olderThanMs);
    final nothing = rowCount == 0 && textOnly == 0 && backups.isEmpty;

    if (!confirm) {
      return jsonResult({
        'summary': nothing
            ? 'DRY-RUN — nothing to purge matching filters.'
            : 'DRY-RUN — would purge $rowCount body BLOB(s) totaling $totalMb MB. Cannot be undone.'
                '${textOnly > 0 ? ' Also removes indexed text left for $textOnly request(s) where that body is not stored.' : ''}'
                '${backups.isNotEmpty ? ' Also deletes the backup(s) holding these sessions: ${backups.join(', ')}.' : ''}',
        'dryRun': true,
        'sessionId': sessionId,
        'olderThanMs': olderThanMs,
        'wouldPurgeRows': rowCount,
        'wouldPurgeBytes': totalBytes,
        'wouldPurgeTextOnly': textOnly,
        'backupsToDelete': backups,
        'nextSteps': [
          if (nothing)
            'Widen the filter — increase olderThanMs or drop sessionId'
          else
            'bodies_purge ${sessionId != null ? "sessionId:$sessionId " : ""}${olderThanMs != null ? "olderThanMs:$olderThanMs " : ""}confirm:true — execute',
        ],
      });
    }

    final (:purged, :textPurged, :sessions) = dao.purgeBodies(sessionId: sessionId, olderThanMs: olderThanMs);
    sessions.forEach(PlaintextIndex.instance.forget);
    final removal = backups.isNotEmpty || purged > 0 || textPurged > 0
        ? deleteBackupsHolding(backups, sessionId: sessionId, olderThanMs: olderThanMs)
        : (deleted: const <String>[], warning: null);
    final scrubWarning = scrubRemovedText(dao, sessionId: sessionId, olderThanMs: olderThanMs);
    final elsewhere = sessions.isEmpty ? const <int>{} : dao.sessionsCapturedElsewhere();
    final capturing = [
      for (final sid in sessions)
        if (SessionRegistry.instance.attachedById(sid) != null || elsewhere.contains(sid)) sid,
    ]..sort();
    return jsonResult({
      'summary': purged == 0 && textPurged == 0
          ? 'No bodies matched filters — nothing purged.'
              '${removal.deleted.isNotEmpty ? ' Deleted the backup(s) holding matching requests: ${removal.deleted.join(', ')}.' : ''}'
          : 'Purged $purged body BLOB(s) (~$totalMb MB). Metadata in http_requests is preserved.'
              '${textPurged > 0 ? ' Removed indexed text for $textPurged request(s) where that body is not stored.' : ''}',
      'purgedBodies': purged,
      'purgedBytes': totalBytes,
      'purgedTextOnly': textPurged,
      'deletedBackups': removal.deleted,
      'sessionId': sessionId,
      'olderThanMs': olderThanMs,
      if (sessions.isNotEmpty) 'purgedSessions': sessions.toList()..sort(),
      'warnings': [
        'Disk space is NOT reclaimed yet — run db_vacuum to compact the file.',
        if (removal.warning != null) removal.warning!,
        if (scrubWarning != null) scrubWarning,
        if (capturing.isNotEmpty)
          'Session(s) ${capturing.join(', ')} are still capturing: bodies the '
              'app still holds in its HTTP profile are fetched again. Detach '
              'first to keep them gone.',
      ],
      'nextSteps': const [
        'db_vacuum — reclaim disk space',
        'db_stats — confirm the new size',
      ],
    });
  } catch (e) {
    return errorResult('bodies_purge failed: $e', kind: ErrorKind.internal, extra: {
      'sessionId': sessionId,
      'olderThanMs': olderThanMs,
      'nextSteps': const [
        'db_stats — confirm DB health',
      ],
    });
  }
}

/// Takes removed words out of the search index pages; returns a warning, with the retry, when that fails.
String? scrubRemovedText(CapturesDao dao, {int? sessionId, int? olderThanMs}) {
  try {
    dao.scrubSearchIndexes();
    return null;
  } on SqliteException catch (e) {
    final filter = [if (sessionId != null) 'sessionId:$sessionId', if (olderThanMs != null) 'olderThanMs:$olderThanMs'];
    return 'The rows are gone, but removed words may remain in the search index pages (${e.message}). '
        'Retry with bodies_purge ${filter.join(' ')} confirm:true.';
  }
}

/// Deletes [backups]; when one cannot go, names the files left and the call that retries.
({List<String> deleted, String? warning}) deleteBackupsHolding(List<String> backups,
    {int? sessionId, int? olderThanMs}) {
  final database = CapturesDatabase.instance;
  try {
    database.deleteBackups(backups);
    return (deleted: backups, warning: null);
  } catch (e) {
    final left = database.backupsHolding(sessionId: sessionId, olderThanMs: olderThanMs);
    final filter = [if (sessionId != null) 'sessionId:$sessionId', if (olderThanMs != null) 'olderThanMs:$olderThanMs'];
    return (
      deleted: [
        for (final name in backups)
          if (!left.contains(name)) name,
      ],
      warning: 'Removed from captures.db, but these backups still hold it: ${left.join(', ')} ($e). '
          'Retry with bodies_purge ${filter.join(' ')} confirm:true.',
    );
  }
}
