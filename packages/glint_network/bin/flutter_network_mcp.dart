import 'package:glint_network/src/util/legacy_install.dart';

import 'glint_network.dart' as current;

/// The retired command; it starts the same entry point, which then only asks to be renamed.
Future<void> main(List<String> args) {
  startedAsLegacyCommand = true;
  return current.main(args);
}
