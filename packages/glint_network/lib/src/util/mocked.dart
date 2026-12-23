import 'dart:convert';

import 'package:glint_core/glint_core.dart' show warpErrorTag, warpMockHeader;
import 'package:vm_service/vm_service.dart' show HttpProfileRequest;

import 'body_decoder.dart';

final _errorMarker = RegExp('$warpErrorTag (m\\S+)(?: (fault:\\w+|blocked))?');

/// `<rule id> <action>` when glint answered or failed the exchange itself, else null.
String? mockMarker({Map<String, dynamic>? requestHeaders, Map<String, dynamic>? responseHeaders, String? error}) {
  final marker = _marker(requestHeaders: requestHeaders, responseHeaders: responseHeaders, error: error);
  return marker == null || _isDelay(marker) ? null : marker;
}

bool _isDelay(String marker) => marker.contains(' delay:');

String? _marker({Map<String, dynamic>? requestHeaders, Map<String, dynamic>? responseHeaders, String? error}) {
  final header = firstHeader(requestHeaders, warpMockHeader) ?? firstHeader(responseHeaders, warpMockHeader);
  if (header != null) return header;
  final match = error == null ? null : _errorMarker.firstMatch(error);
  return match == null ? null : [match[1], match[2]].nonNulls.join(' ');
}

/// [mockMarker] for a live profile entry.
String? mockMarkerOf(HttpProfileRequest r) {
  final request = r.request;
  final response = r.response;
  final requestFailed = request?.hasError ?? false;
  final responseFailed = response?.hasError ?? false;
  return mockMarker(
    requestHeaders: request == null || requestFailed ? null : request.headers,
    responseHeaders: response == null || responseFailed ? null : response.headers,
    error: requestFailed ? request?.error : (responseFailed ? response?.error : null),
  );
}

/// `<rule id> delay:<ms>` when glint only held back a live entry whose response is the server's own.
String? delayMarkerOf(HttpProfileRequest r) {
  final request = r.request;
  if (request == null || request.hasError) return null;
  final marker = _marker(requestHeaders: request.headers);
  return marker != null && _isDelay(marker) ? marker : null;
}

Map<String, dynamic>? _headers(Map<String, Object?> row, String column) {
  final raw = row[column];
  if (raw is! String || !raw.contains(warpMockHeader)) return null;
  try {
    return jsonDecode(raw) as Map<String, dynamic>;
  } on FormatException {
    return null;
  }
}

/// [mockMarker] for a stored `http_requests` row.
String? mockMarkerOfRow(Map<String, Object?> row) => mockMarker(
      requestHeaders: _headers(row, 'request_headers_json'),
      responseHeaders: _headers(row, 'response_headers_json'),
    );

/// [delayMarkerOf] for a stored `http_requests` row.
String? delayMarkerOfRow(Map<String, Object?> row) {
  final marker = _marker(requestHeaders: _headers(row, 'request_headers_json'));
  return marker != null && _isDelay(marker) ? marker : null;
}
