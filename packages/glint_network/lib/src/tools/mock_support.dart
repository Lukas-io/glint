import 'dart:async';

import 'package:dart_mcp/server.dart';
import 'package:glint_core/glint_core.dart';

import '../state/session.dart';
import '../util/scope.dart';
import 'error_kind.dart';
import 'result.dart';

/// The live attached session a mock call acts on; history and dead sessions have no app to mock.
({AttachedSession? session, Scope? scope, CallToolResult? error}) resolveMockTarget(Map<String, Object?> args) {
  final (scope, scopeError) = resolveScope(args);
  if (scopeError != null) return (session: null, scope: null, error: scopeError);
  final session = scope!.isLive ? SessionRegistry.instance.attachedById(scope.sessionId) : null;
  if (session == null) {
    return (
      session: null,
      scope: scope,
      error: errorResult(
        'Session ${scope.sessionId} is not attached, so there is no running app to mock.',
        kind: ErrorKind.noSession,
        extra: {
          'scope': scope.toBlock(),
          'nextSteps': const [
            'network_attach: connect to the running debug app first',
            'network_status: see which apps are reachable',
          ],
        },
      ),
    );
  }
  session.touch();
  return (session: session, scope: scope, error: null);
}

/// A failed interceptor call as a reply the agent can branch on.
CallToolResult mockFailure(Object error, Scope scope) {
  CallToolResult reply(String detail, ErrorKind kind, List<String> nextSteps) =>
      errorResult(detail, kind: kind, extra: {'detail': detail, 'scope': scope.toBlock(), 'nextSteps': nextSteps});
  const unresponsive = [
    'Bring the app to the foreground and resume it if it is paused at a breakpoint, then retry',
    'network_status: check the session is still reachable',
  ];
  if (error is TimeoutException) {
    return reply('The app did not answer in time.', ErrorKind.unresponsiveVm, unresponsive);
  }
  if (error is! WarpException) {
    return reply('Mocking failed: $error', ErrorKind.internal, const [
      'network_unmock: see which rules are active before trusting any',
      'network_status: check the session is attached',
    ]);
  }
  return switch (error.failure) {
    WarpFailure.unresponsive => reply(error.detail, ErrorKind.unresponsiveVm, unresponsive),
    WarpFailure.noIsolate => reply(error.detail, ErrorKind.mockUnavailable, const [
        'network_status: check the app is attached and still running',
        'Mocking needs a debug build of a Dart or Flutter app that uses dart:io HTTP',
      ]),
    WarpFailure.installFailed => reply(
          'Could not install the in-app interceptor, so nothing is mocked: ${error.detail}',
          ErrorKind.mockUnavailable, const [
        'Run a debug build (flutter run); profile and release builds cannot be mocked',
        'If this is a debug build, its Dart SDK differs from what glint supports: report_issue with this detail',
      ]),
    WarpFailure.taken => reply(
          'Another glint_network server already mocks this method and endpoint (rule ${error.detail}), so nothing changed.',
          ErrorKind.mockConflict, [
        'network_unmock id:"${error.detail}": remove its rule (its requests then reach the real server), then retry',
        'network_unmock: see every rule and who owns it',
      ]),
    WarpFailure.rejected =>
      reply('The in-app interceptor rejected the call: ${error.detail}', ErrorKind.internal, const [
        'network_unmock: see the rules the app holds now',
        'network_unmock all:true, then add the rule again',
      ]),
  };
}

/// One rule as the agent reads it.
Map<String, Object?> ruleView(Map<String, Object?> wire, String owner) => {
      'id': wire['id'],
      'rule': WarpRule.describe(wire),
      'hits': wire['hits'] ?? 0,
      if (wire['owner'] != owner) 'owner': 'another glint_network server',
      if (wire['expired'] == true)
        'state': 'lapsed: its glint stopped renewing it, so matching requests fail unsent until it is removed or '
            'the ${warpBlockSeconds ~/ 60} minute limit passes',
    };
