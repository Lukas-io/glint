import 'dart:async';
import 'dart:convert';

import 'package:dart_mcp/server.dart';
import 'package:glint_core/glint_core.dart';

import '../config/body_decryption.dart';
import '../mock/mock_engine.dart';
import 'error_kind.dart';
import 'mock_support.dart';
import 'result.dart';

final networkMockTool = Tool(
  name: 'network_mock',
  description: 'Make ONE exact endpoint of the running debug app fail, delay or answer with your content, to '
      'reach error and loading states or prove a fix. No app code, proxy or certificate. Give `url`, `method` and '
      'one of: `status` (with `body` or `json`), `fault`, or `delayMs` alone (GET/HEAD only). While the rule is '
      'active, a matching POST, PUT, PATCH, DELETE or OPTIONS from the main isolate over dart:io is answered or '
      'failed inside the app and not sent. NOT covered, so these reach the real server: requests sent before '
      'glint reinstalls the rule after a hot restart; other isolates; native SDKs; a client that sets its own '
      'findProxy and is made under another HttpOverrides after the mock is set (glint reports its first write and '
      'covers it from then on; calling network_mock again covers it sooner); anything after network_unmock, detach '
      'or exit; and if glint is lost, reads after ${warpLeaseSeconds}s and writes after failing unsent for '
      '${warpBlockSeconds ~/ 60} more minutes. Use a test account for payments. An app that runs inside '
      'HttpOverrides.runZoned gets failures instead of the mock. Setting a mock walks the app\'s heap once and can '
      'freeze it briefly. An endpoint another glint_network server mocks is refused with `mock_conflict`.',
  inputSchema: Schema.object(
    properties: {
      'url': Schema.string(
        description: 'Full endpoint, e.g. https://host/v1/orders. Scheme, host, port and path must match; the '
            'query is ignored, so leave it out. No wildcards.',
      ),
      'method': Schema.string(description: '${warpMethods.join(', ')}.'),
      'status': Schema.int(description: 'Answer with this status (200 to 599). Defaults to 200 when a body is given.'),
      'json': Schema.combined(
        description: 'Response body as any JSON value; sets content-type application/json. Not with `body`.',
      ),
      'body': Schema.string(description: 'Response body as text. Not with `json`.'),
      'headers': Schema.object(
        description: 'Response headers, name to value.',
        additionalProperties: Schema.string(),
      ),
      'fault': Schema.string(
        description: '`offline`: the connection fails as with no network. `reset`: closed with no response. '
            '`timeout`: never answered, so only the app\'s own timeout ends it. Not with status, body or headers.',
      ),
      'delayMs': Schema.int(
        description: 'Wait this long (up to $warpMaxDelayMs) before the answer or fault. Alone, on GET or HEAD, '
            'the real response follows the wait. Not with `timeout`.',
      ),
      'sessionId': Schema.int(description: 'Attached session. Omit when exactly one is attached.'),
      'appNameContains': Schema.string(description: 'Pick the session by app-name substring instead of sessionId.'),
    },
    required: ['url', 'method'],
  ),
);

final _headerName = RegExp(r"^[!#$%&'*+.^_`|~0-9a-z-]+$");
final _headerValue = RegExp(r'^[\t\x20-\x7e]*$');
const _framingHeaders = {'content-length', 'transfer-encoding', 'connection'};

({WarpRule? rule, CallToolResult? error}) _parse(Map<String, Object?> args) {
  CallToolResult fail(String why, [ErrorKind kind = ErrorKind.badArgument, List<String>? nextSteps]) =>
      errorResult(why, kind: kind, extra: {
        'detail': why,
        'nextSteps': nextSteps ??
            const [
              'network_mock url:"https://host/path" method:"GET" status:503',
              'network_mock url:"https://host/path" method:"POST" status:200 json:{"ok":true}',
              'network_mock url:"https://host/path" method:"GET" fault:"offline"',
            ],
      });
  ({WarpRule? rule, CallToolResult? error}) bad(String why) => (rule: null, error: fail(why));

  final url = (args['url'] as String?)?.trim() ?? '';
  final urlProblem = WarpRule.urlProblem(url);
  if (urlProblem != null) return bad(urlProblem);
  final method = (args['method'] as String?)?.trim().toUpperCase() ?? '';
  if (!warpMethods.contains(method)) return bad('`method` is required: ${warpMethods.join(', ')}.');
  WarpFault? fault;
  if (args['fault'] case final String name) {
    fault = WarpFault.values.where((f) => f.name == name).firstOrNull;
    if (fault == null) return bad('`fault` must be timeout, offline or reset, not `$name`.');
  }
  if (args['json'] != null && args['body'] != null) return bad('Give `json` or `body`, not both.');
  final headers = <String, String>{
    if (args['headers'] case final Map<Object?, Object?> given)
      for (final e in given.entries) '${e.key}'.toLowerCase(): '${e.value}',
  };
  for (final MapEntry(key: name, :value) in headers.entries) {
    if (!_headerName.hasMatch(name)) return bad('`headers` name "$name" is not a valid HTTP header name.');
    if (_framingHeaders.contains(name)) return bad('`headers` cannot set "$name"; glint sets it to match the body.');
    if (!_headerValue.hasMatch(value)) {
      return bad('`headers` value of "$name" may only hold printable ASCII, without line breaks.');
    }
  }
  final text = args['json'] != null ? jsonEncode(args['json']) : args['body'] as String?;
  final body = text == null ? null : utf8.encode(text);
  var status = args['status'] as int?;
  if (status == null && (body != null || headers.isNotEmpty)) status = 200;
  if (body != null && body.isNotEmpty) {
    headers.putIfAbsent(
      'content-type',
      () => args['json'] != null || _isJson(text!) ? 'application/json; charset=utf-8' : 'text/plain; charset=utf-8',
    );
  }
  final delay = args['delayMs'] as int?;
  if (fault != null && status != null) {
    return bad('A fault has no response: drop `fault` or `status`/`body`/`headers`.');
  }
  if (status != null && (status < 200 || status > 599)) return bad('`status` must be between 200 and 599.');
  if (delay != null && (delay < 0 || delay > warpMaxDelayMs)) {
    return bad('`delayMs` must be between 0 and $warpMaxDelayMs.');
  }
  if (fault == WarpFault.timeout && delay != null) return bad('A timeout never answers, so drop `delayMs`.');
  if (body != null && body.length > warpMaxBodyBytes) return bad('The body is over $warpMaxBodyBytes bytes.');
  if (body != null && body.isNotEmpty && (status == 204 || status == 304)) {
    return bad('Status $status cannot carry a body.');
  }
  if (fault == null && status == null) {
    if (delay == null) return bad('Nothing to do: give `status`, `body`, `json`, `fault` or `delayMs`.');
    if (!warpIsRead(method)) {
      return (
        rule: null,
        error: fail(
          'A delayed $method would still reach the real server, so it is refused.',
          ErrorKind.writeNotForwarded,
          [
            'network_mock url:"$url" method:"$method" delayMs:$delay status:200 json:{...}: delay, then answer',
            'network_mock url:"$url" method:"$method" delayMs:$delay fault:"reset": delay, then fail',
          ],
        ),
      );
    }
  }
  return (
    rule: WarpRule(
      id: MockEngine.instance.nextRuleId(),
      owner: MockEngine.instance.owner,
      method: method,
      url: url,
      status: status,
      headers: headers.isEmpty ? null : headers,
      body: body,
      delayMs: delay,
      fault: fault,
    ),
    error: null,
  );
}

/// When the rule stops applying, and what a matching request does then.
String _ends(WarpRule rule) {
  const manual = 'It ends on network_unmock, detach or exit, after which requests reach the real server.';
  final lapse = warpIsRead(rule.method)
      ? 'If glint loses contact for ${warpLeaseSeconds}s of app running time the app drops it.'
      : 'If glint loses contact, matching requests fail unsent after ${warpLeaseSeconds}s, and ${warpBlockSeconds ~/ 60} '
          'minutes later the app drops the rule and they reach the real server.';
  return '$manual $lapse';
}

bool _isJson(String text) {
  try {
    jsonDecode(text);
    return true;
  } on FormatException {
    return false;
  }
}

FutureOr<CallToolResult> networkMock(CallToolRequest request) async {
  final args = request.arguments ?? const <String, Object?>{};
  final parsed = _parse(args);
  if (parsed.error != null) return parsed.error!;
  final rule = parsed.rule!;
  final target = resolveMockTarget(args);
  if (target.error != null) return target.error!;
  final session = target.session!;
  final scope = target.scope!;
  try {
    final added = await MockEngine.instance.add(session, rule);
    final isolates = session.vm.httpProfilingIsolates.length;
    final inFlight = added.inFlight;
    final warnings = [
      if (added.replaced.isNotEmpty) 'Replaced your earlier rule ${added.replaced.join(', ')} on this endpoint.',
      if (rule.url.startsWith('https:'))
        'Mocked, delayed and other-method responses on this URL carry no TLS certificate, so an app that checks '
            'response.certificate will reject them.',
      if (!added.state.logging)
        'HttpClient.enableTimelineLogging is false in the app: the mock works, but requests are not captured or '
            'marked, so check hits, and an offline or lapsed rule fails every method on its URL.',
      if (added.sweepMs > slowSweepMs)
        'Finding the app\'s existing HttpClients walked its heap; the app may have frozen for about ${added.sweepMs}ms.',
      if (inFlight == null)
        'Could not check for requests already under way; one sent just before this rule may reach the real server.'
      else if (inFlight > 0)
        '$inFlight matching request(s) may already be under way; those are NOT covered and reach the real server.',
      if (isolates > 1)
        '${isolates - 1} other isolate(s) of this app also make HTTP; their requests are NOT covered and reach the real server.',
      if (added.state.count('customClients') > 0)
        'The app builds its own HttpClient wrapper, so clients inside it may be covered only a few seconds after they are made.',
      if (rule.body != null && BodyDecryptionConfig.active != null)
        'This app encrypts bodies; the mock body is sent as written, so the app may fail to decrypt it.',
      if (rule.fault == WarpFault.timeout)
        'A timeout only ends if the app\'s request has its own timeout; otherwise it waits until network_unmock.',
    ];
    return jsonResult({
      'scope': scope.toBlock(),
      'summary': 'Mock ${rule.id} is active: ${WarpRule.describe(added.rule)}. ${_ends(rule)}',
      'rule': ruleView(added.rule, MockEngine.instance.owner),
      'coverage': 'dart:io HTTP of the main isolate: ${added.state.clients} existing HttpClient(s) and those '
          'made through HttpClient() from now on, except one with its own findProxy made under another HttpOverrides '
          '(its first write reaches the server). Requests inside HttpOverrides.runZoned fail instead of being mocked. '
          'Not covered: native SDK traffic, other isolates, WebSocket frames, and requests sent after a hot restart '
          'before glint reinstalls the rule.',
      if (warnings.isNotEmpty) 'warnings': warnings,
      'nextSteps': [
        'Trigger the request in the app, then network_unmock: check hits is above 0 before trusting the result',
        'network_list marks the exchange mocked:"${rule.id} ..."',
        'network_unmock id:"${rule.id}" when done',
      ],
    }, scopeSessionId: scope.sessionId, scopeNote: scope.note);
  } catch (e) {
    return mockFailure(e, scope);
  }
}
