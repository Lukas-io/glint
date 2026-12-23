import 'dart:io';

import 'package:glint_core/glint_core.dart';

/// Stops [process] and everything below it, the way its [HelperStop] says, and sends no signal once it is gone.
Future<void> killProcessTree(Process process) {
  final stop = ProcessRegistry.instance.stopFor(process);
  return killTree(process.pid, handle: process, signal: stop.signal, grace: stop.grace);
}
