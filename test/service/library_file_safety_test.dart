import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/convert_to_epub/create_epub.dart';
import 'package:anx_reader/service/convert_to_epub/section.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:flutter_test/flutter_test.dart';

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
    final root = await Directory.systemTemp.createTemp('reader-handle-');
    final live = File('${root.path}/db.db')..writeAsStringSync('live');
    final incoming = File('${root.path}/source.db')..writeAsStringSync('new');
    final child = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'''$file=[IO.File]::Open($env:ANX_LOCK_FILE,'Open','Read','Read')
      [Console]::WriteLine('ready')
      [Console]::ReadLine() | Out-Null
      $file.Close()'''
    ], environment: {
      'ANX_LOCK_FILE': live.path
    });
    try {
      expect(
          await child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 30)),
          'ready');
      final result = await DatabaseSyncManager.replaceDatabaseSafely(
          sourceDbPath: incoming.path,
          localDbPath: live.path,
          closeDatabase: () async {},
          openDatabaseFn: () async {},
          validateFn: (_) async => DatabaseValidationResult.valid());
      expect(result.isSuccess, false);
      expect(live.readAsStringSync(), 'live');
      expect(incoming.readAsStringSync(), 'new');
    } finally {
      await child.stdin.close();
      await child.exitCode.timeout(const Duration(seconds: 10), onTimeout: () {
        child.kill();
        return -1;
      });
      await root.delete(recursive: true);
    }
  }, skip: !Platform.isWindows);
}
