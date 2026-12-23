import 'dart:convert';

import 'package:glint_core/glint_core.dart' show warpErrorTag, warpMockHeader;
import 'package:vm_service/vm_service.dart' show HttpProfileRequest;

import 'body_decoder.dart';

final _errorMarker = RegExp('$warpErrorTag (m\\S+)(?: (fault:\\w+|blocked))?');

/// `<rule id> <action>` when glint mocked the exchange these headers or error belong to, else null.
String? mockMarker({Map<String, dynamic>? requestHeaders, Map<String, dynamic>? responseHeaders, String? error}) {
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

/// [mockMarker] for a stored `http_requests` row.
String? mockMarkerOfRow(Map<String, Object?> row) {
  Map<String, dynamic>? headers(String column) {
    final raw = row[column];
    if (raw is! String || !raw.contains(warpMockHeader)) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } on FormatException {
      return null;
    }
  }

  return mockMarker(
    requestHeaders: headers('request_headers_json'),
    responseHeaders: headers('response_headers_json'),
  );
}
