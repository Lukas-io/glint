import 'dart:async';

import 'package:dart_mcp/server.dart';

import '../mock/mock_engine.dart';
import 'error_kind.dart';
import 'mock_support.dart';
import 'result.dart';

final networkUnmockTool = Tool(
  name: 'network_unmock',
  description: 'List or remove the mocks made by network_mock. With no `id` and no `all` it only lists them with '
      'their hit counts. `id` removes one, even another glint_network server\'s. `all:true` removes this server\'s '
      'mocks and leaves other servers\' in place. Requests of a removed mock reach the real server again.',
  inputSchema: Schema.object(
    properties: {
      'id': Schema.string(description: 'Rule id from network_mock or the list.'),
      'all': Schema.bool(description: 'Remove every rule this server set.'),
      'sessionId': Schema.int(description: 'Attached session. Omit when exactly one is attached.'),
      'appNameContains': Schema.string(description: 'Pick the session by app-name substring instead of sessionId.'),
    },
  ),
);

String _endpoints(List<Map<String, Object?>> rules) => [for (final r in rules) '${r['method']} ${r['url']}'].join(', ');

FutureOr<CallToolResult> networkUnmock(CallToolRequest request) async {
  final args = request.arguments ?? const <String, Object?>{};
  final id = (args['id'] as String?)?.trim();
  final all = args['all'] == true;
  if (id != null && id.isNotEmpty && all) {
    const why = 'Give `id` or `all:true`, not both.';
    return errorResult(why, kind: ErrorKind.badArgument, extra: const {
      'detail': why,
      'nextSteps': ['network_unmock id:"<rule id>"', 'network_unmock all:true'],
    });
  }
  final target = resolveMockTarget(args);
  if (target.error != null) return target.error!;
  final session = target.session!;
  final scope = target.scope!;
  final engine = MockEngine.instance;
  List<Map<String, Object?>> views(List<Map<String, Object?>> rules) =>
      [for (final r in rules) ruleView(r, engine.owner)];
  try {
    final listing = await engine.list(session);
    final rules = listing.rules;
    if (!all && (id == null || id.isEmpty)) {
      return jsonResult({
        'scope': scope.toBlock(),
        'summary': rules.isEmpty ? 'No mocks; the app talks to the real network.' : '${rules.length} mock(s) active.',
        'rules': views(rules),
        'nextSteps': rules.isEmpty
            ? const ['network_mock url:"https://host/path" method:"GET" status:503']
            : ['network_unmock id:"${rules.last['id']}" or all:true'],
      }, scopeSessionId: scope.sessionId, scopeNote: scope.note);
    }
    if (!all && !rules.any((r) => r['id'] == id)) {
      final why = 'No rule with id `$id`.';
      return errorResult(why, kind: ErrorKind.notFound, extra: {
        'detail': why,
        'scope': scope.toBlock(),
        'ruleIds': [for (final r in rules) r['id']],
        'nextSteps': const ['network_unmock: list the rules', 'network_unmock all:true: remove every rule'],
      });
    }
    final result = await engine.remove(session, all ? null : id);
    final remaining = result.state.rules.length;
    final theirs = result.removed.where((r) => r['owner'] != engine.owner).length;
    final left = result.state.rules.where((r) => r['owner'] != engine.owner).map((r) => r['id']).join(', ');
    return jsonResult({
      'scope': scope.toBlock(),
      'summary': result.removed.isEmpty
          ? 'Removed nothing. ${remaining == 0 ? 'The app already talks to the real network.' : '$remaining mock(s) still active.'}'
          : 'Removed ${result.removed.length} mock(s). These reach the real server again: '
              '${_endpoints(result.removed)}. ${remaining == 0 ? 'The app\'s own network settings are restored.' : '$remaining still active.'}',
      if (theirs > 0 || (all && left.isNotEmpty))
        'warnings': [
          if (theirs > 0) 'This removed another glint_network server\'s mock; its requests are real now.',
          if (all && left.isNotEmpty)
            'Left in place, owned by another glint_network server: $left. Remove by id if you must.',
        ],
      'removed': views(result.removed),
      'remaining': remaining,
      'nextSteps': const ['Trigger the request in the app again to see the real response'],
    }, scopeSessionId: scope.sessionId, scopeNote: scope.note);
  } catch (e) {
    return mockFailure(e, scope);
  }
}
