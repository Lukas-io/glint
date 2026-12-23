import 'dart:async';

import 'package:dart_mcp/server.dart';
import 'package:glint_core/glint_core.dart' show ProcessRegistry;

import '../instructions/glint_instructions.dart';
import '../version.dart';
import 'session.dart';
import 'tool.dart';

/// The glint MCP server. Registers every tool in [kDefaultGlintTools]
/// against a single [GlintSession] held for the connection's lifetime.
base class GlintMcpServer extends MCPServer with ToolsSupport, LoggingSupport {
  GlintMcpServer.fromStreamChannel(
    super.channel, {
    GlintSession? session,
    List<GlintTool> tools = kDefaultGlintTools,
  })  : session = session ?? GlintSession(),
        _tools = tools,
        super.fromStreamChannel(
          implementation: Implementation(name: 'glint', version: glintVersion),
          instructions: kGlintInstructions,
        ) {
    this.session.progressNotifier = notifyProgress;
    this.session.watches.notifier = (event) => log(LoggingLevel.notice, event, logger: 'glint.watch');
  }

  final GlintSession session;
  final List<GlintTool> _tools;

  @override
  FutureOr<InitializeResult> initialize(InitializeRequest request) async {
    final result = await super.initialize(request);
    for (final tool in _tools) {
      registerTool(
        tool.registeredDefinition,
        (req) => tool.invoke(session, req),
        validateArguments: false,
      );
    }
    return result;
  }

  @override
  Future<void> shutdown() async {
    await session.runs.closeForExit();
    await session.detachAll();
    await ProcessRegistry.instance.stopAll();
    session.watches.close();
    session.explore.close();
    await super.shutdown();
  }
}
