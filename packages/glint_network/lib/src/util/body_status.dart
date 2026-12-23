/// Per side in `http_requests.request_removed` and `response_removed`: 0 nothing recorded, else why the body is not there.
const int evictedBody = 1;

/// Removed by `bodies_purge`.
const int purgedBody = 2;

/// The completed exchange had no body on this side, noted before the other side's removal unfetches the row.
const int noBody = 3;

/// The `http_requests` column for [which].
String removedColumn(String which) => which == 'request' ? 'request_removed' : 'response_removed';

/// Merged into a tool reply as `bodyStatus`: `stored`, `empty`, `pending`, `evicted`, `purged` or `unavailable` (not stored, cause unknown); [settled] means no process still captures the session.
Map<String, Object?> bodyStatusFor({
  required Map<String, Object?> row,
  required String which,
  required bool hasBytes,
  bool settled = false,
}) {
  if (hasBytes) return const {'bodyStatus': 'stored'};

  final size = row[which == 'request' ? 'request_size' : 'response_size'] as int?;
  final fetched = (row['bodies_fetched'] as int? ?? 0) != 0;
  final attempts = row['body_fetch_attempts'] as int? ?? 0;

  if (size == 0) return const {'bodyStatus': 'empty'};
  final removed = row[removedColumn(which)] as int? ?? 0;
  if (removed == noBody) return const {'bodyStatus': 'empty'};
  if (removed == evictedBody) {
    return const {
      'bodyStatus': 'evicted',
      'reason': 'Removed by the database size cap to make room.',
      'nextStep': 'Reproduce the request to capture it again; GLINT_NETWORK_MAX_DB_BYTES raises the cap.',
    };
  }
  if (removed == purgedBody) {
    return const {
      'bodyStatus': 'purged',
      'reason': 'Removed by bodies_purge.',
      'nextStep': 'Reproduce the request to capture it again.',
    };
  }
  final bodiless = row['method'] == 'HEAD' || row['status_code'] == 304;
  if (fetched && (bodiless || size == null || size < 0)) return const {'bodyStatus': 'empty'};
  if (!fetched && attempts == 0 && !settled) return const {'bodyStatus': 'pending'};
  return {
    'bodyStatus': 'unavailable',
    if (attempts > 0) 'fetchAttempts': attempts,
    'reason': 'Not stored: never saved, or removed since.',
    'nextStep': 'Reproduce the request to capture it again.',
  };
}

/// Renders an `http_requests` content-length [size] into agent-facing fields,
/// disambiguating the VM profiler's sentinels (issue #62). dart:io reports
/// `contentLength == -1` when the size is unknown ahead of the body (chunked
/// transfer-encoding, or no `Content-Length` header) — which reads as a bug or
/// "no body" if surfaced raw. We therefore:
/// - `size >= 0`  -> `{'contentLength': size}` (a real byte count, 0 = empty),
/// - `size == -1` -> `{'sizeKnown': false}` (chunked/unknown; the actual size
///   is only known once the body is read — pair with `bodyStatus` to tell a
///   chunked-but-present body from a genuinely empty one),
/// - `size == null` -> `{}` (column not populated).
Map<String, Object?> sizeFields(
  int? size, {
  String key = 'contentLength',
  String unknownKey = 'sizeKnown',
}) {
  if (size == null) return const {};
  if (size < 0) return {unknownKey: false};
  return {key: size};
}
