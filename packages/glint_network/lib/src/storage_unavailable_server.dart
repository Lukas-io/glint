import 'dart:io' as io;

import 'package:dart_mcp/server.dart';
import 'package:dart_mcp/stdio.dart';

import 'tools/error_kind.dart';
import 'tools/result.dart';
import 'version.dart';

/// Completes the handshake when SQLite cannot be loaded, so the client is told the fix instead of seeing a dead server.
base class StorageUnavailableServer extends MCPServer with ToolsSupport {
  StorageUnavailableServer.fromStreamChannel(super.channel, {required String reason})
      : super.fromStreamChannel(
          implementation: Implementation(name: 'glint_network', version: packageVersion),
          instructions: 'TELL THE USER: $_message $_fix Reason: $reason',
        ) {
    registerTool(
      Tool(
        name: 'network_status',
        description: 'glint_network cannot start. Call to get the reason and the fix.',
        inputSchema: Schema.object(),
      ),
      (_) => errorResult(
        _message,
        kind: ErrorKind.storageUnavailable,
        extra: {
          'detail': reason,
          'nextSteps': const [_fix]
        },
      ),
    );
  }

  factory StorageUnavailableServer.stdio({required String reason}) =>
      StorageUnavailableServer.fromStreamChannel(stdioChannel(input: io.stdin, output: io.stdout), reason: reason);
}

const String _message = 'glint_network could not load SQLite, so it cannot capture anything.';

const String _fix = 'Install the SQLite library (Debian/Ubuntu: sudo apt-get install libsqlite3-0, '
    'Fedora: sudo dnf install sqlite-libs, Alpine: apk add sqlite-libs), then restart the MCP client.';
