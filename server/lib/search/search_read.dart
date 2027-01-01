import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class SearchCancelled implements Exception {
  const SearchCancelled();
}

// A single sqlite3_step can sort an entire library before the worker gets
// its first row. Its synchronous call cannot service a ReceivePort. Use the
// progress callback on this dedicated read connection, never kill an isolate
// holding a WAL snapshot or interrupt the application's main connection.
final _sqlite = open.openSqlite();
final _allocate = _sqlite.lookupFunction<Pointer<Uint8> Function(Int32),
    Pointer<Uint8> Function(int)>('sqlite3_malloc');
final _free = _sqlite.lookupFunction<Void Function(Pointer<Uint8>),
    void Function(Pointer<Uint8>)>('sqlite3_free');
typedef _Check = Int32 Function(Pointer<Uint8>);
final _progress = _sqlite.lookupFunction<
    Void Function(
        Pointer<Void>, Int32, Pointer<NativeFunction<_Check>>, Pointer<Uint8>),
    void Function(Pointer<Void>, int, Pointer<NativeFunction<_Check>>,
        Pointer<Uint8>)>('sqlite3_progress_handler');
int _cancelled(Pointer<Uint8> flag) => flag.value;

Future<T> searchRead<T>(
    String path, Future<void>? abort, T Function(Database) run) async {
  if (abort == null) return _worker(path, 0, run);
  // Only the owner writes this byte. Its lifetime covers the entire worker,
  // including statement finalization and disposal on all exception paths.
  final flag = _allocate(1);
  if (flag == nullptr) throw OutOfMemoryError();
  flag.value = 0;
  var active = true;
  unawaited(abort.then((_) {
    if (active) flag.value = 1;
  }));
  try {
    try {
      final result = await _worker(path, flag.address, run);
      if (flag.value != 0) throw const SearchCancelled();
      return result;
    } on SqliteException {
      if (flag.value != 0) throw const SearchCancelled();
      rethrow;
    }
  } finally {
    active = false;
    _free(flag);
  }
}

// Pass an address rather than capturing the owner's Future or its listeners.
Future<T> _worker<T>(String path, int address, T Function(Database) run) =>
    Isolate.run(() {
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        if (address != 0) {
          final flag = Pointer<Uint8>.fromAddress(address);
          if (flag.value != 0) throw const SearchCancelled();
          _progress(db.handle.cast(), 1000,
              Pointer.fromFunction<_Check>(_cancelled, 1), flag);
        }
        db.execute('BEGIN');
        return run(db);
      } finally {
        db.dispose();
      }
    });
