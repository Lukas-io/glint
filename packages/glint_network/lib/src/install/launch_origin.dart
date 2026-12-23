import 'dart:io' as io;

import 'package:path/path.dart' as p;

import '../util/network_env.dart';
import '../version.dart';
import 'repo_layout.dart';

/// The pub cache whose `dart pub global activate` launcher started this process, or null when it was started another way.
String? launchingPubCache() {
  if (isAotBuild) return null;
  final script = io.Platform.script.toFilePath();
  final marker = '${p.separator}global_packages${p.separator}$packageName${p.separator}';
  final at = script.indexOf(marker);
  if (at >= 0) return script.substring(0, at);
  final cache = pubCacheDir();
  return cache != null && _isPathActivated(cache, script) ? cache : null;
}

/// A path activation runs the checkout's file or its snapshot; only `pub global run` passes an absolute `--packages`.
bool _isPathActivated(String cache, String script) {
  final global = p.join(cache, 'global_packages', packageName);
  final lock = io.File(p.join(global, 'pubspec.lock'));
  if (!lock.existsSync()) return false;
  if (!packageArguments().any((a) => p.isAbsolute(a.substring('--packages='.length)))) return false;
  final text = lock.readAsStringSync();
  if (!text.contains('source: path')) return false;
  final path = RegExp(r'^\s+path: "?([^"\n]+)"?\s*$', multiLine: true).firstMatch(text)?.group(1);
  if (path == null) return false;
  final root = p.normalize(p.join(global, path));
  final snapshots = p.join('.dart_tool', 'pub', 'bin', packageName);
  final at = p.normalize(script).indexOf('${p.separator}$snapshots${p.separator}');
  return at < 0 ? p.equals(root, p.dirname(p.dirname(p.normalize(script)))) : p.isWithin(script.substring(0, at), root);
}

/// The `--packages` option this process was started with, to hand to a child Dart process.
List<String> packageArguments() => [
      for (final a in io.Platform.executableArguments)
        if (a.startsWith('--packages=')) a
    ];

/// `$PUB_CACHE`, else the Dart SDK's default location.
String? pubCacheDir() {
  final env = networkEnv;
  final override = env['PUB_CACHE'];
  if (override != null && override.isNotEmpty) return override;
  if (io.Platform.isWindows) {
    final appData = env['LOCALAPPDATA'] ?? env['APPDATA'];
    return appData == null || appData.isEmpty ? null : p.join(appData, 'Pub', 'Cache');
  }
  final home = env['HOME'];
  return home == null || home.isEmpty ? null : p.join(home, '.pub-cache');
}
