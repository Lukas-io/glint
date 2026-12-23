import 'dart:convert';
import 'dart:io' as io;

import 'package:path/path.dart' as p;

import '../config/auto_attach_config.dart';
import '../vm/dtd_discovery.dart';
import 'install.dart' as install_cmd;
import 'repo_layout.dart';
import '../util/network_env.dart';

/// `glint_network setup` — interactive first-run wizard.
///
/// Six numbered steps, each opt-in via y/N prompt:
///
/// 1. Welcome + overview.
/// 2. Detect MCP host config (Claude Code today; setup spec lists the
///    others but they're out of scope for 0.7.4).
/// 3. Scaffold the MCP entry into the right config file.
/// 4. Discover running `flutter run` instances via the 0.6.2 DTD
///    discovery directory; offer auto-attach for any combination.
/// 5. Offer `install` (AOT compile) for sub-100ms startup.
/// 6. Verify + summary.
///
/// All filesystem writes are confirmed before they happen. The wizard
/// never silently changes anything.
Future<void> runSetup(List<String> args) async {
  io.stdout.writeln('');
  io.stdout.writeln('glint_network setup');
  io.stdout.writeln('=========================');
  io.stdout.writeln(
    'Interactive first-run wizard. Each step is opt-in (default: skip).',
  );
  io.stdout.writeln('You can re-run setup any time to adjust.');
  io.stdout.writeln('');

  await _stepScaffoldHostConfig();
  io.stdout.writeln('');

  await _stepAutoAttach();
  io.stdout.writeln('');

  await _stepInstall();
  io.stdout.writeln('');

  io.stdout.writeln('---');
  io.stdout.writeln('Setup complete.');
  io.stdout.writeln('');
  io.stdout.writeln(
    'Restart your MCP host (Claude Code: /quit then re-open) to pick up '
    'the new configuration.',
  );
  io.stdout.writeln('');
}

Future<void> _stepScaffoldHostConfig() async {
  io.stdout.writeln('--- Step 1: MCP host config ---');
  io.stdout.writeln(
    '0.7.4 supports Claude Code (~/.claude.json or project-level '
    '.mcp.json). Cursor / Windsurf / Zed are on the roadmap; add them '
    'manually for now.',
  );

  final home = networkEnv['HOME'];
  if (home == null || home.isEmpty) {
    io.stdout.writeln(
      'Skipping: HOME env var not set, can\'t locate ~/.claude.json.',
    );
    return;
  }
  final globalPath = p.join(home, '.claude.json');
  final globalExists = io.File(globalPath).existsSync();
  final localPath = p.join(io.Directory.current.path, '.mcp.json');
  final localExists = io.File(localPath).existsSync();

  io.stdout.writeln(
    'Detected: '
    '${globalExists ? "$globalPath (exists)" : "$globalPath (missing)"}; '
    '${localExists ? "$localPath (exists)" : "$localPath (missing)"}.',
  );

  final retired = [
    for (final path in [if (globalExists) globalPath, if (localExists) localPath])
      ...retiredEntries(path, _readJson(path)),
  ];
  if (retired.isNotEmpty) {
    io.stdout.writeln(retired.join('\n'));
    io.stdout.writeln('Setup does not edit these. Make the change, then restart your agent host.');
    return;
  }
  if (globalExists && _hasMcpEntry(_readJson(globalPath), 'glint-network')) {
    io.stdout.writeln(
      'Already registered in ~/.claude.json under "glint-network". '
      'Skipping scaffold.',
    );
    return;
  }
  if (localExists && _hasMcpEntry(_readJson(localPath), 'glint-network')) {
    io.stdout.writeln(
      'Already registered in $localPath under "glint-network". '
      'Skipping scaffold.',
    );
    return;
  }

  final useGlobal = _ask(
    'Register globally in ~/.claude.json (yes) or as project-level '
    '.mcp.json in cwd (no)?',
    defaultNo: false,
  );
  final targetPath = useGlobal ? globalPath : localPath;
  if (!_ask('Write the MCP entry to $targetPath?', defaultNo: false)) {
    io.stdout.writeln('Skipping scaffold.');
    return;
  }

  final existing = _readJson(targetPath);
  final mcpServers = (existing['mcpServers'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
  mcpServers['glint-network'] = <String, Object?>{
    'type': 'stdio',
    'command': 'glint_network',
  };
  existing['mcpServers'] = mcpServers;
  _writeJson(targetPath, existing);
  io.stdout.writeln('Wrote $targetPath.');
}

Future<void> _stepAutoAttach() async {
  io.stdout.writeln('--- Step 2: auto-attach for running apps ---');
  final candidates = DtdDiscovery.discover(cwd: null).where((c) => c.isLive).toList();
  if (candidates.isEmpty) {
    io.stdout.writeln(
      'No running DTDs found. Start `flutter run` for any app you want '
      'auto-attached, then re-run setup.',
    );
    return;
  }
  io.stdout.writeln(
    'Found ${candidates.length} running DTD(s). For each, optionally '
    'enable auto-attach by package name:',
  );

  final fileConfig = AutoAttachConfig.loadFromFile();
  final allowed = fileConfig.allowed.toList();
  final denied = fileConfig.denied.toList();

  for (final c in candidates) {
    final ws = c.workspaceRoot ?? '(unknown workspace)';
    final pkg = _extractPackageName(ws);
    if (allowed.any((p) => p.toLowerCase() == pkg.toLowerCase())) {
      io.stdout.writeln('  $ws → "$pkg" already in allowlist; skipped.');
      continue;
    }
    if (_ask('  $ws → add "$pkg" to auto-attach?', defaultNo: false)) {
      allowed.add(pkg);
    }
  }

  if (allowed.length == fileConfig.allowed.length) {
    io.stdout.writeln('No changes to auto-attach config.');
    return;
  }
  AutoAttachConfig.set(allowed: allowed, denied: denied);
  final wrote = AutoAttachConfig.writeToFile();
  if (wrote) {
    io.stdout.writeln(
      'Persisted to ${AutoAttachConfig.filePath()}. Effective on next '
      'MCP-host restart.',
    );
  } else {
    io.stdout.writeln(
      'Failed to persist (filesystem error). The change is in memory '
      'for THIS process only.',
    );
  }
}

Future<void> _stepInstall() async {
  io.stdout.writeln('--- Step 3: AOT compile (recommended) ---');
  io.stdout.writeln(
    '`dart pub global activate` ships a JIT wrapper that recompiles on '
    'every spawn (~1–2s cold). AOT cuts startup to <100ms and avoids '
    'MCP-host handshake races.',
  );
  if (!_ask('Run `glint_network install` now?', defaultNo: false)) {
    io.stdout.writeln('Skipping. You can run it later with that command.');
    return;
  }
  await install_cmd.runInstall(const []);
}

Map<String, Object?> _readJson(String path) {
  try {
    final raw = io.File(path).readAsStringSync();
    final decoded = jsonDecode(raw);
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {/* fall through */}
  return <String, Object?>{};
}

void _writeJson(String path, Map<String, Object?> data) {
  final file = io.File(path);
  if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(data),
  );
}

bool _hasMcpEntry(Map<String, Object?> json, String key) {
  final servers = json['mcpServers'];
  if (servers is! Map) return false;
  return servers.containsKey(key);
}

/// One report per MCP entry in [config] that still uses a retired name; it never prints a value that could be a secret.
List<String> retiredEntries(String path, Map<String, Object?> config) {
  final projects = config['projects'];
  return [
    ..._retiredServers(path, config['mcpServers']),
    if (projects is Map)
      for (final project in projects.entries)
        if (project.value case final Map<dynamic, dynamic> settings)
          ..._retiredServers('$path (project ${project.key})', settings['mcpServers']),
  ];
}

List<String> _retiredServers(String location, Object? servers) {
  if (servers is! Map) return const [];
  final reports = <String>[];
  for (final server in servers.entries) {
    final entry = server.value;
    if (entry is! Map) continue;
    final name = '${server.key}';
    final steps = _renameSteps(name, entry, servers['glint-network']);
    if (steps.isEmpty) continue;
    reports.add('Old names in $location, entry "$name":\n${steps.map((s) => '  - $s').join('\n')}');
  }
  return reports;
}

List<String> _renameSteps(String name, Map<dynamic, dynamic> entry, Object? current) {
  final command = '${entry['command']}';
  final newCommand = _isLegacyExecutable(command) ? _swapName(command) : null;
  final targets = _legacyTargets(entry);
  final envNames = _envNames(entry).toSet();
  final oldEnv = envNames.where(_isLegacyEnvName).toList();
  final oldInArgs = _oldNamesInArgs(entry);
  final oldEntryName = name == 'flutter-network';
  if (!oldEntryName && newCommand == null && targets.isEmpty && oldEnv.isEmpty && oldInArgs.isEmpty) {
    return const [];
  }
  if (oldEntryName && current is Map) return _mergeSteps(entry, current);
  return [
    if (oldEntryName) 'rename the entry to "glint-network"',
    if (newCommand != null) 'set "command" to "$newCommand"',
    for (final target in targets) 'in "args", replace "$target" with "${_swapTarget(target)}"',
    for (final old in oldInArgs)
      envNames.contains(currentEnvName(old))
          ? 'in "args", delete $old; ${currentEnvName(old)} is already set in "env"'
          : 'in "args", rename $old to ${currentEnvName(old)} and keep its value',
    for (final old in oldEnv)
      envNames.contains(currentEnvName(old))
          ? 'in "env", delete $old; ${currentEnvName(old)} is already set'
          : 'in "env", rename $old to ${currentEnvName(old)} and keep its value',
  ];
}

/// Settings whose values are safe to print, with what choosing between two values means.
const Map<String, String> _comparableSettings = {
  'DATA_DIR': 'each folder has its own capture history, and only the chosen one is shown',
  'NO_PERSIST': 'true keeps captures in memory only, anything else saves them to disk',
  'AUTO_ATTACH': 'these apps are attached to automatically',
  'AUTO_ATTACH_DENY': 'these apps are never attached automatically',
  'CAPABILITIES': 'only these tool groups are on',
  'DISABLE': 'these tool groups are off',
};

/// Settings that change what is kept or shown even when only the "glint-network" entry sets them.
const Set<String> _checkedBothWays = {'DATA_DIR', 'NO_PERSIST'};

/// What to do with the old entry when a "glint-network" one already sits beside it.
List<String> _mergeSteps(Map<dynamic, dynamic> old, Map<dynamic, dynamic> current) {
  final before = _settings(old);
  final after = _settings(current);
  final steps = [
    for (final key in {...before.keys, ...after.keys})
      if (before[key] != after[key] && (before.containsKey(key) || _checkedBothWays.contains(key)))
        _difference(key, before[key], after[key]),
  ];
  return steps.isEmpty
      ? ['delete this entry; "glint-network" already has the same settings']
      : [...steps, 'then delete this entry'];
}

String _difference(String key, String? before, String? after) {
  final meaning = _comparableSettings[key];
  String shown(String? value) => value == null
      ? 'the default'
      : meaning == null
          ? 'a value not shown here'
          : '"$value"';
  final name = '$envPrefix$key';
  final note = meaning == null ? '' : ' ($meaning)';
  return after == null
      ? 'move $name, set to ${shown(before)}, to the "glint-network" entry$note'
      : '$name differs: this entry has ${shown(before)}, "glint-network" has ${shown(after)}$note; '
          'keep the one you want in "glint-network"';
}

/// Each setting an entry gives, by variable name without its prefix; a flag wins over env, as it does at startup.
Map<String, String> _settings(Map<dynamic, dynamic> entry) {
  final env = entry['env'] is Map ? entry['env'] as Map : const {};
  final words = _isWrapper(entry) ? _words(entry) : _args(entry);
  final variables = <String, String>{
    for (final pair in env.entries) '${pair.key}': '${pair.value}',
    for (final word in words)
      if (RegExp(r'^([A-Z][A-Z0-9_]*)=(.*)$').firstMatch(word) case final match?) match.group(1)!: match.group(2)!,
  };
  final settings = <String, String>{
    for (final prefix in [legacyEnvPrefix, envPrefix])
      for (final variable in variables.entries)
        if (variable.key.startsWith(prefix)) variable.key.substring(prefix.length): variable.value,
  };
  for (var i = 0; i < words.length; i++) {
    if (!words[i].startsWith('--')) continue;
    final equals = words[i].indexOf('=');
    final flag = words[i].substring(2, equals < 0 ? null : equals);
    final next = i + 1 < words.length && !words[i + 1].startsWith('-') ? words[i + 1] : null;
    final value = equals < 0 ? next ?? 'true' : words[i].substring(equals + 1);
    if (flag == 'no-auto-discover-dtd') {
      settings['AUTO_DISCOVER_DTD'] = 'false';
    } else {
      settings[flag.toUpperCase().replaceAll('-', '_')] = value;
    }
  }
  if (settings.remove('NO_PERSIST')?.toLowerCase() == 'true') settings['NO_PERSIST'] = 'true';
  return settings;
}

List<String> _args(Map<dynamic, dynamic> entry) =>
    entry['args'] is List ? (entry['args'] as List).map((a) => '$a').toList() : const [];

/// The args split into words with quotes removed, so a `sh -c` or `cmd /c` script is read too.
List<String> _words(Map<dynamic, dynamic> entry) => [
      for (final arg in _args(entry))
        for (final match in RegExp('(?:"[^"]*"|\'[^\']*\'|[^\\s;&|"\'])+').allMatches(arg))
          match.group(0)!.replaceAll(RegExp('["\']'), ''),
    ];

Iterable<String> _envNames(Map<dynamic, dynamic> entry) =>
    entry['env'] is Map ? (entry['env'] as Map).keys.map((k) => '$k') : const [];

bool _isLegacyEnvName(String name) => name.startsWith(legacyEnvPrefix);

Set<String> _oldNamesInArgs(Map<dynamic, dynamic> entry) => {
      for (final arg in _args(entry))
        for (final match in RegExp('$legacyEnvPrefix[A-Z0-9_]+').allMatches(arg)) match.group(0)!,
    };

/// The words in the args that launch the old command; a path given to an option is left alone, as the data folder keeps the old name.
Set<String> _legacyTargets(Map<dynamic, dynamic> entry) {
  final launcher = p.windows.basenameWithoutExtension('${entry['command']}');
  final wrapper = _isWrapper(entry);
  if (!wrapper && !const {'dart', 'flutter', 'fvm'}.contains(launcher)) return const {};
  final words = _words(entry);
  return {
    for (var i = 0; i < words.length; i++)
      if (_isLegacyTarget(words[i]) ||
          (wrapper && _isLegacyExecutable(words[i]) && !_isPathValue(words[i], i == 0 ? '' : words[i - 1])))
        words[i],
  };
}

bool _isWrapper(Map<dynamic, dynamic> entry) =>
    const {'sh', 'bash', 'zsh', 'cmd', 'env'}.contains(p.windows.basenameWithoutExtension('${entry['command']}'));

bool _isPathValue(String word, String previous) =>
    word.startsWith('-') || word.contains('=') || previous == '--data-dir' || previous == 'cd';

bool _isLegacyExecutable(String command) => p.windows.basenameWithoutExtension(command) == legacyName;

bool _isLegacyTarget(String word) =>
    word == legacyName || word.endsWith(':$legacyName') || word.endsWith('$legacyName.dart');

/// [path] with only the command name swapped, keeping its directory and extension.
String _swapName(String path) {
  final at = path.lastIndexOf(legacyName);
  return path.replaceRange(at, at + legacyName.length, packageName);
}

String _swapTarget(String target) => target.contains(':$legacyName') ? '$packageName:$packageName' : _swapName(target);

/// Best-effort package-name extraction from a workspaceRoot path. The
/// last non-empty path segment is usually the project folder, which on
/// Flutter conventions matches the pubspec name. Falls back to the
/// folder name verbatim — the user can rename via auto_attach_config.
String _extractPackageName(String workspaceRoot) {
  final cleaned = workspaceRoot.replaceAll('\\', '/').trimRight();
  final segments = cleaned.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return workspaceRoot;
  return segments.last;
}

/// Reads a y/N prompt from stdin. Returns true on 'y' / 'yes' (case-
/// insensitive). On empty enter, returns the prompt's default. On EOF
/// (e.g. non-interactive run like CI piping `cat /dev/null`), returns
/// false — safer to skip than to proceed without confirmation.
bool _ask(String question, {bool defaultNo = true}) {
  final hint = defaultNo ? '[y/N]' : '[Y/n]';
  io.stdout.write('$question $hint ');
  final raw = io.stdin.readLineSync();
  if (raw == null) {
    io.stdout.writeln('(no input — skipping)');
    return false;
  }
  final trimmed = raw.trim().toLowerCase();
  if (trimmed.isEmpty) return !defaultNo;
  return trimmed == 'y' || trimmed == 'yes';
}
