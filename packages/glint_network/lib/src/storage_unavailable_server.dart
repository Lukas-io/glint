import 'dart:io' as io;

import 'package:dart_mcp/server.dart';
import 'package:dart_mcp/stdio.dart';

import 'tools/error_kind.dart';
import 'tools/result.dart';
import 'version.dart';

/// Completes the handshake when SQLite cannot be loaded, so the client is told the fix instead of seeing a dead server.
base class StorageUnavailableServer extends MCPServer with ToolsSupport {
  StorageUnavailableServer.fromStreamChannel(super.channel,
      {required String reason, required Future<Map<String, Object?>?> Function() build})
      : super.fromStreamChannel(
          implementation: Implementation(name: 'glint_network', version: packageVersion),
          instructions: 'TELL THE USER: $_message Reason: $reason. Call network_status for the next step.',
        ) {
    registerTool(
      Tool(
        name: 'network_status',
        description: 'Call to see why glint_network cannot capture yet, whether its own build is done, and what to do.',
        inputSchema: Schema.object(),
      ),
      (_) async {
        final state = await build();
        final next = state?['nextStep'] as String?;
        return errorResult(
          _message,
          kind: ErrorKind.storageUnavailable,
          extra: {
            'detail': state?['reason'] ?? reason,
            if (state != null) 'build': state['state'],
            'nextSteps': [
              if (state?['state'] == 'building')
                'Wait a minute, call network_status again, and restart the MCP client once build is "ready".'
              else if (next != null)
                next,
              if (next == null || state?['state'] == 'failed') _fix,
            ]
          },
        );
      },
    );
  }

  factory StorageUnavailableServer.stdio(
          {required String reason, required Future<Map<String, Object?>?> Function() build}) =>
      StorageUnavailableServer.fromStreamChannel(stdioChannel(input: io.stdin, output: io.stdout),
          reason: reason, build: build);
}

const String _message = 'glint_network could not load SQLite, so it cannot capture anything.';

const String _fix = 'Install the SQLite library (Debian/Ubuntu: sudo apt-get install libsqlite3-0, '
    'Fedora: sudo dnf install sqlite-libs, Alpine: apk add sqlite-libs), then restart the MCP client.';
