import 'dart:io' as io;

import '../install/repo_layout.dart';
import 'network_env.dart';

/// Set by the exec shim `install` writes for the `flutter_network_mcp` command, which runs the native binary directly.
const String launchedAsEnv = 'GLINT_NETWORK_LAUNCHED_AS';

/// Set by the `flutter_network_mcp` entry point before it calls the main one.
bool startedAsLegacyCommand = false;

/// The retired flutter_network_mcp names this process was started with, and what replaces them.
class LegacyUse {
  const LegacyUse({
    this.oldPackage = false,
    this.oldCommand = false,
    this.oldEnvNames = const [],
    this.replacedEnvNames = const {},
  });

  /// Installed from the old flutter_network_mcp repository.
  final bool oldPackage;

  /// Started by the `flutter_network_mcp` command.
  final bool oldCommand;

  final List<String> oldEnvNames;

  /// Old names whose new name is also set, so they only need deleting.
  final Set<String> replacedEnvNames;

  bool get any => oldPackage || oldCommand || oldEnvNames.isNotEmpty;

  String get detail => 'Old names in use: ${[
        if (oldPackage) 'the $legacyName package',
        if (oldCommand) 'the $legacyName command',
        ...oldEnvNames,
      ].join(', ')}.';

  List<String> get steps => [
        if (oldPackage) 'Run `$legacyName update` to move this install to the glint repository.',
        if (oldCommand)
          'In the MCP config, set this server\'s command to `glint_network` and rename its entry to "glint-network".',
        for (final name in oldEnvNames)
          replacedEnvNames.contains(name)
              ? 'In the MCP config env (or shell profile), delete $name; ${currentEnvName(name)} is already set.'
              : 'In the MCP config env (or shell profile), rename $name to ${currentEnvName(name)}.',
        if (any) 'Restart the agent host.',
      ];

  /// The notice to show the user; null when nothing old is in use.
  String? get notice => any ? '$legacyName is retired. $detail ${steps.join(' ')}' : null;
}

/// Reads the signals: package name, the launching command (entry point or shim marker) and env var names.
LegacyUse detectLegacyUse({String package = packageName, Map<String, String>? env, bool? oldCommand}) {
  final e = env ?? io.Platform.environment;
  final names = legacyEnvNames(e);
  return LegacyUse(
    oldPackage: package == legacyName,
    oldCommand: oldCommand ?? (startedAsLegacyCommand || e[launchedAsEnv] == legacyName),
    oldEnvNames: names,
    replacedEnvNames: {
      for (final name in names)
        if (e.containsKey(currentEnvName(name))) name,
    },
  );
}

/// The legacy use of this process, computed on first read.
final LegacyUse legacyUse = detectLegacyUse();
