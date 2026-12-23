import 'dart:convert';

/// How a mocked request fails instead of getting a response.
enum WarpFault {
  /// Held open with no reply, so only the app's own timeout ends it.
  timeout,

  /// The connection fails as with no network.
  offline,

  /// The connection is closed before any response bytes.
  reset,
}

/// Largest response body a rule carries.
const warpMaxBodyBytes = 1024 * 1024;

/// Longest delay a rule applies.
const warpMaxDelayMs = 600000;

/// The methods a rule can name.
const warpMethods = ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS'];

/// Whether [method] only reads, so a delayed request may still reach the server.
bool warpIsRead(String method) => method == 'GET' || method == 'HEAD';

/// The identity a rule and a request are matched by: scheme, host, port and path, without the query.
String warpKey(Uri uri) {
  var host = uri.host.toLowerCase();
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  var path = uri.path.replaceAll(RegExp('//+'), '/');
  if (path.length > 1 && path.endsWith('/')) path = path.substring(0, path.length - 1);
  if (path.isEmpty) path = '/';
  return '${uri.scheme.toLowerCase()}://$host:${uri.port}$path';
}

/// One mock rule: one method on one exact endpoint, and what the app gets instead.
class WarpRule {
  WarpRule({
    required this.id,
    required this.owner,
    required this.method,
    required this.url,
    this.status,
    this.headers,
    this.body,
    this.delayMs,
    this.fault,
  });

  final String id;

  /// The glint process that renews the rule.
  final String owner;
  final String method;
  final String url;
  final int? status;
  final Map<String, String>? headers;
  final List<int>? body;
  final int? delayMs;
  final WarpFault? fault;

  /// Whether a matching request is sent on to the real server.
  bool get reachesServer => fault == null && status == null;

  /// What is wrong with [url] as an endpoint, or null when it is exact.
  static String? urlProblem(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https')) || uri.host.isEmpty) {
      return '`url` must be a full http:// or https:// endpoint, such as https://host/path.';
    }
    if (url.contains('*')) return '`url` is one exact endpoint; wildcards are not supported.';
    if (uri.hasQuery || uri.hasFragment) {
      return 'Drop the query and fragment from `url`; a rule matches every query of its path.';
    }
    if (uri.userInfo.isNotEmpty) return '`url` must not carry credentials.';
    return null;
  }

  /// The rule as the interceptor stores it, with the [hits] it had before a reinstall.
  Map<String, Object?> toWire({int hits = 0}) => {
        'id': id,
        'owner': owner,
        'method': method,
        'url': url,
        'status': status,
        'headers': headers,
        'body': body == null ? null : base64.encode(body!),
        'delayMs': delayMs,
        'fault': fault?.name,
        'hits': hits,
      };

  /// One line saying what the rule does.
  static String describe(Map<String, Object?> wire) {
    final delay = wire['delayMs'] == null ? '' : ' after ${wire['delayMs']}ms';
    final fault = wire['fault'];
    final status = wire['status'];
    final bytes = wire['bodyBytes'] as int? ?? 0;
    final what = fault != null
        ? 'fault $fault$delay'
        : status != null
            ? '$status${bytes == 0 ? '' : ' ($bytes bytes)'}$delay'
            : 'the real response$delay';
    return '${wire['method']} ${wire['url']} -> $what';
  }
}
