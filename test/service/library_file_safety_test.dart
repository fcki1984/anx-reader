import 'dart:io';

import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/convert_to_epub/create_epub.dart';
import 'package:anx_reader/service/convert_to_epub/section.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/sqlite3.dart' as native;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('strict UTF-8, concurrent conversions and untouched namesakes',
      () async {
    final root = await Directory.systemTemp.createTemp('reader-audit-');
    testTempDirOverride = root;
    try {
      final file = File('${root.path}/input.txt');
      for (final input in [
        'Cafe et du soleil.',
        'Été à Noël, été à Montréal.',
        'Für Müller grüßen wir die Schüler.',
      ]) {
        file.writeAsStringSync(input);
        expect(readFileWithEncoding(file), input);
      }
      final sentinel = File('${root.path}/Sample/sibling')
        ..createSync(recursive: true)
        ..writeAsStringSync('safe');
      final other = File('${root.path}/Sample.epub')..writeAsStringSync('safe');
      final converted = await Future.wait([
        for (final name in ['Sample', 'Sample', '../Sample'])
          createEpub(name, 'Someone', [Section('Start', 'Text', 1)])
      ]);
      expect(converted.map((e) => e.path).toSet(), hasLength(3));
      for (final file in converted) {
        expect(file.parent.path, root.path);
        final bytes = file.readAsBytesSync();
        expect(String.fromCharCodes(bytes.sublist(30, 30 + bytes[26])),
            'mimetype');
        expect(bytes[8], 0);
      }
      expect(sentinel.readAsStringSync(), 'safe');
      expect(other.readAsStringSync(), 'safe');
    } finally {
      testTempDirOverride = null;
      await root.delete(recursive: true);
    }
  });

  test('Windows occupied library file survives failed rename', () async {
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('reader-handle-');
    addTearDown(() => root.delete(recursive: true));
    String create(String name) {
      final path = '${root.path}/$name.db';
      final db = native.sqlite3.open(path);
      try {
        db.execute('CREATE TABLE sample (value TEXT)');
        db.execute('INSERT INTO sample VALUES (?)', [name]);
      } finally {
        db.dispose();
      }
      return path;
    }

    String read(String path) {
      final db = native.sqlite3.open(path, mode: native.OpenMode.readOnly);
      try {
        return db.select('SELECT value FROM sample').single['value'] as String;
      } finally {
        db.dispose();
      }
    }

    final live = create('live');
    final incoming = create('new');
    final opened = <String>[];
    Future<DatabaseSyncResult> restore() =>
        DatabaseSyncManager.replaceDatabaseSafely(
            sourceDbPath: incoming,
            localDbPath: live,
            closeDatabase: () async {},
            openDatabaseFn: () async {
              opened.add(read(live));
            },
            validateFn: (path) async {
              expect(read(path), 'new');
              return DatabaseValidationResult.valid();
            });

    // A real Windows SQLite handle denies rename until the other reader closes.
    final reader = native.sqlite3.open(live, mode: native.OpenMode.readOnly);
    try {
      expect(reader.select('SELECT value FROM sample').single['value'], 'live');
      expect((await restore()).isSuccess, false);
      expect(opened, ['live']);
      expect(read(live), 'live');
      expect(read(incoming), 'new');
    } finally {
      reader.dispose();
    }
    expect((await restore()).isSuccess, true);
    expect(opened, ['live', 'new']);
    expect(read(live), 'new');
    expect(read(incoming), 'new');
  }, skip: !Platform.isWindows);
}
