import 'dart:async';
import 'dart:io' as io;

import '../util/network_env.dart';
import 'install_store.dart';
import 'launch_origin.dart';
import 'self_install.dart';

const String _handedOffEnv = 'GLINT_NETWORK_SQLITE_HANDOFF';

/// Runs this command in a process that has SQLite, sharing stdio, and exits with it; returns why when that is impossible.
Future<String> handOffForSqlite(List<String> args, {required bool serving}) async {
  if (networkEnv[_handedOffEnv] != null) return 'the replacement process could not load it either';
  final io.Process child;
  try {
    final command = await _commandWithSqlite(serving: serving);
    child = await io.Process.start(
      command.first,
      [...command.skip(1), ...args],
      mode: io.ProcessStartMode.inheritStdio,
      environment: {_handedOffEnv: '1'},
    );
  } on StateError catch (e) {
    return e.message;
  } on Object catch (e) {
    return '$e';
  }
  var signalled = false;
  for (final signal in [io.ProcessSignal.sigterm, io.ProcessSignal.sigint]) {
    try {
      signal.watch().listen((s) {
        signalled = true;
        child.kill(s);
      });
    } on Object {
      continue;
    }
  }
  final code = await child.exitCode;
  io.exit(signalled ? 0 : code);
}

/// `dart run` for a source checkout, else a native build; a [serving] session never waits for that build.
Future<List<String>> _commandWithSqlite({required bool serving}) async {
  final script = io.Platform.script.toFilePath();
  final cache = launchingPubCache();
  if (cache == null) {
    if (!script.endsWith('.dart')) throw StateError('this build has no SQLite library beside it');
    return [io.Platform.resolvedExecutable, 'run', script];
  }
  final store = InstallStore(cache);
  final ready = store.finishedBuild();
  if (ready != null) return [ready];
  if (serving) {
    await startSelfInstall(forStorage: true);
    throw StateError('this system has no SQLite library, so a native server that carries its own has to be built');
  }
  io.stderr.writeln('glint_network: no system SQLite found; building a native server first (needs network once).');
  final build = await io.Process.start(
    io.Platform.resolvedExecutable,
    [
      ...packageArguments(),
      script,
      'install',
      '--if-needed',
      if (selfInstallBlocker() != null) '--keep-launcher',
    ],
  );
  await Future.wait(
      [build.stdout.listen(io.stderr.add).asFuture<void>(), build.stderr.listen(io.stderr.add).asFuture<void>()]);
  final code = await build.exitCode;
  if (code != 0) throw StateError('the native build exited $code');
  final executable = store.readState()?.executable;
  if (executable == null) throw StateError('the native build recorded no executable');
  return [executable];
}
