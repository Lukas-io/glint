import 'dart:io' as io;

import 'install_store.dart';
import 'launch_origin.dart';
import 'install.dart';
import 'repo_layout.dart';

/// `glint_network update` subcommand: re-runs
/// `dart pub global activate glint_network` to fetch the latest release from
/// pub.dev, then re-AOTs the binary if the user previously ran
/// `glint_network install` (detected via the `.compiled` marker
/// written by [runInstall]).
///
/// User-initiated only. The MCP server NEVER auto-runs this from the
/// running process — self-update from a live process would break the
/// MCP-host handshake and risk replacing the binary mid-call. The startup
/// version check (`UpdateCheck`) nudges the user toward this subcommand
/// when an upgrade is available; running it is up to them.
Future<void> runUpdate(List<String> args) async {
  io.stderr.writeln(
    'glint_network update: re-activating $packageName from pub.dev …',
  );

  final io.Process activate;
  try {
    activate = await io.Process.start(
      'dart',
      activateArgs(),
      mode: io.ProcessStartMode.inheritStdio,
    );
  } on io.ProcessException catch (e) {
    io.stderr.writeln(
      'glint_network update: failed to spawn `dart` (${e.message}). '
      'Is the Dart SDK on your PATH? Install from https://dart.dev/get-dart, '
      'verify with `which dart`, then retry.',
    );
    io.exitCode = 127;
    return;
  }
  final activateCode = await activate.exitCode;
  if (activateCode != 0) {
    io.stderr.writeln(
      'glint_network update: pub global activate exited '
      '$activateCode. See dart output above.',
    );
    io.exitCode = activateCode;
    return;
  }

  await _retireLegacyPackage();

  if (wantsAotAfterUpdate()) {
    io.stderr.writeln(
      'glint_network update: re-compiling (you previously ran '
      '`glint_network install`) …',
    );
    final code = await _installActivated();
    if (code != 0) {
      io.exitCode = code;
      io.stderr.writeln(
        'glint_network update: re-compile failed. The JIT wrapper '
        'is in place from `pub global activate` — restart your MCP host '
        'to pick it up. Run `glint_network install` manually to '
        're-attempt the AOT compile.',
      );
      return;
    }
  }

  io.stderr.writeln(
    'glint_network update: done. Restart your MCP host to load '
    'the new version.',
  );
}

/// Runs `install` through the launcher just activated, so the new version is built rather than this one.
Future<int> _installActivated() async {
  final cache = pubCacheDir();
  if (cache == null) return 70;
  try {
    final install = await io.Process.start(
      InstallStore(cache).launcherPath,
      ['install'],
      mode: io.ProcessStartMode.inheritStdio,
      runInShell: io.Platform.isWindows,
    );
    return await install.exitCode;
  } on io.ProcessException {
    return 127;
  }
}

/// Activates the latest pub.dev release, which also moves a git install over; `--overwrite` lets glint_network take over the `flutter_network_mcp` command still owned by the old package.
List<String> activateArgs() => ['pub', 'global', 'activate', packageName, '--overwrite'];

/// Deactivates the old flutter_network_mcp package once glint_network owns both commands.
Future<void> _retireLegacyPackage() async {
  try {
    final list = await io.Process.run('dart', ['pub', 'global', 'list']);
    if (!'${list.stdout}'.split('\n').any((l) => l.startsWith('$legacyName '))) return;
    final r = await io.Process.run('dart', ['pub', 'global', 'deactivate', legacyName]);
    io.stderr.writeln(r.exitCode == 0
        ? 'glint_network update: removed the old $legacyName package; set your MCP config command to glint_network, because the $legacyName command no longer captures.'
        : 'glint_network update: could not remove the old $legacyName package (${'${r.stderr}'.trim()}); '
            'run `dart pub global deactivate $legacyName` yourself.');
  } on io.ProcessException {
    return;
  }
}
