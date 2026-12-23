import 'dart:ffi';
import 'dart:io' as io;

import 'package:sqlite3/sqlite3.dart' as sql;

/// Whether this process can use SQLite, loading the system's copy first when pub compiled the server without the bundled one.
bool ensureSqlite() => _sqliteWorks() || (_loadSystemSqlite() && _sqliteWorks());

bool _sqliteWorks() {
  try {
    sql.sqlite3.openInMemory()
      ..execute('CREATE VIRTUAL TABLE probe USING fts5(x)')
      ..close();
    return true;
  } on Object {
    return false;
  }
}

/// Puts the system SQLite where Dart's process lookup finds it; macOS already has it there.
bool _loadSystemSqlite() {
  try {
    if (io.Platform.isWindows) {
      DynamicLibrary.open('winsqlite3.dll');
      return true;
    }
    if (!io.Platform.isLinux) return false;
    const lazyAndGlobal = 0x101;
    final process = DynamicLibrary.process();
    final malloc = process.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
    final dlopen = process.lookupFunction<Pointer<Void> Function(Pointer<Uint8>, Int32),
        Pointer<Void> Function(Pointer<Uint8>, int)>('dlopen');
    for (final name in const ['libsqlite3.so.0', 'libsqlite3.so']) {
      final units = [...name.codeUnits, 0];
      final pointer = malloc(units.length)..asTypedList(units.length).setAll(0, units);
      if (dlopen(pointer, lazyAndGlobal) != nullptr) return true;
    }
    return false;
  } on Object {
    return false;
  }
}
