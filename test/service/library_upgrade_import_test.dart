import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/kindle_import.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:charset/charset.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'webdavStatus': true});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root =
        await Directory.systemTemp.createTemp('anx old library with spaces ');
    testDocumentsPathOverride = root.path;
    testTempDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
  });
  tearDown(() async {
    await DBHelper.close();
    DBHelper.upgradedFrom = null;
    DBHelper.needsCoverRepair = false;
    testDocumentsPathOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });

  test('fresh install and same-version reopen do not claim a migration',
      () async {
    await DBHelper().initDB();
    await DBHelper.close();
    final db = await DBHelper().initDB();
    expect(await db.getVersion(), currentDbVersion);
    expect(await bookDao.selectNotDeleteBooks(), isEmpty);
    expect(DBHelper.upgradedFrom, isNull);
    expect(DBHelper.needsCoverRepair, isFalse);
  });

  for (final old in [1, 2, 6]) {
    test('v$old upgrade preserves same-prefix files, paths, notes and progress',
        () async {
      final path = '${root.path}/databases/app_database.db';
      final legacy =
          await openDatabase(path, version: old, onCreate: (db, version) async {
        await db.execute(createBookSQL);
        await db.execute(createNoteSQL);
        if (old >= 2) {
          await db.execute('ALTER TABLE tb_books ADD COLUMN rating REAL');
        }
        if (old == 6) {
          await db.execute('ALTER TABLE tb_books ADD COLUMN group_id INTEGER');
          await db.execute('ALTER TABLE tb_notes ADD COLUMN reader_note TEXT');
        }
      });
      addTearDown(() async {
        if (legacy.isOpen) await legacy.close();
      });
      const prefix = 'file/Long book title matching another book';
      final files = [
        '$prefix 1.epub',
        '$prefix 2.epub',
        // Windows cannot create a path containing colons. Keep the original
        // Android timestamp fixture on filesystems that can represent it.
        if (old < 6)
          Platform.isWindows
              ? '$prefix-2019-08-03 14-02-13.epub'
              : '$prefix-2019-08-03 14:02:13.epub',
        if (old == 6) r'file\older-windows.epub',
      ];
      final other = File(getBasePath('file/unrelated.dat'))
        ..writeAsStringSync('unrelated');
      const base = '/data/user/0/com.anxcye.anx_reader/app_flutter/';
      for (final (i, file) in files.indexed) {
        File(getBasePath(file)).writeAsStringSync('book $i');
        final cover = 'cover/cover $i.png';
        File(getBasePath(cover)).writeAsStringSync('cover $i');
        await legacy.insert('tb_books', {
          'title': 'book $i',
          'file_path': old == 1 ? '$base$file' : file,
          'cover_path': old == 1 ? '$base$cover' : cover,
          'create_time': '2019-01-01',
          'update_time': '2019-01-01',
          'last_read_position': 'position $i',
          'is_deleted': 0,
          if (old == 6) 'group_id': 19,
        });
      }
      await legacy.insert('tb_notes', {'book_id': 1, 'content': 'kept'});
      await legacy.close();

      final upgraded = await DBHelper().initDB();
      expect(DBHelper.upgradedFrom, old);
      expect(await upgraded.getVersion(), currentDbVersion);
      expect((await upgraded.query('tb_notes')).single['content'], 'kept');
      for (final (i, file) in files.indexed) {
        final row = await bookDao.selectBookById(i + 1);
        expect(row.filePath, isNot(contains(':')));
        expect(row.lastReadPosition, 'position $i');
        expect(row.groupId, old == 6 ? 19 : 0);
        expect(File(row.fileFullPath).readAsStringSync(), 'book $i');
        expect(File(row.coverFullPath).readAsStringSync(), 'cover $i');
        expect(File(getBasePath(file)).readAsStringSync(), 'book $i');
      }
      expect(other.readAsStringSync(), 'unrelated');
    });
  }

  test('fingerprints match renamed files but distinguish an edited edition',
      () async {
    await DBHelper().initDB();
    final source = File(getBasePath('file/volume.epub'))
      ..writeAsStringSync('old');
    final renamed = source.copySync('${root.path}/new title.epub');
    final edited = File('${root.path}/volume.epub')..writeAsStringSync('new');
    final book = Book.mock().copyWith(
        id: -1,
        title: 'volume',
        filePath: 'file/volume.epub',
        md5: await MD5Service.calculateFileMd5(source.path));
    book.id = await bookDao.save(book);
    final results =
        await MD5Service.checkImportFiles([renamed.path, edited.path]);
    expect(results.first.isDuplicate, isTrue);
    expect(results.first.duplicateBook?.id, book.id);
    expect(results.last.isDuplicate, isFalse);
  });

  test(
      'legacy text with short lines survives conversion and keeps TXT provenance',
      () async {
    const text = '第一章\r\n旧书\r\n第二章\r\n回家';
    final file = File('${root.path}/book.txt');
    for (final bytes in [
      gbk.encode(text),
      utf16.encode(text),
      const Utf16Encoder().encodeUtf16Le(text, true),
      utf32.encode(text),
      const Utf32Encoder().encodeUtf32Le(text, true)
    ]) {
      await file.writeAsBytes(bytes);
      expect(readFileWithEncoding(file), text);
      final epub = await convertFromTxt(file);
      final book = Book.mock().copyWith(filePath: 'file/book.epub');
      await epub.copy(book.fileFullPath);
      expect(await isConvertedTxt(book), isTrue);
      expect(await file.readAsBytes(), bytes);
      await File(book.fileFullPath).delete();
      expect(await isConvertedTxt(book), isFalse);
    }
  });

  for (final ext in ['mobi', 'azw3']) {
    test(
        '$ext distinguishes truncated, encrypted and unsupported files before WebView',
        () async {
      final file = File('${root.path}/sample.$ext');
      await file.writeAsString('broken');
      await expectLater(
          getBookMetadata(file), throwsA(KindleImportError.damaged));
      final bytes = Uint8List(350);
      bytes.setAll(60, 'BOOKMOBI'.codeUnits);
      bytes.setAll(104, 'MOBI'.codeUnits);
      final header = ByteData.sublistView(bytes)
        ..setUint16(76, 1)
        ..setUint32(78, 88)
        ..setUint16(88, 2)
        ..setUint16(100, 1);
      await file.writeAsBytes(bytes);
      await expectLater(
          getBookMetadata(file), throwsA(KindleImportError.encrypted));
      header
        ..setUint16(100, 0)
        ..setUint16(88, 999);
      await file.writeAsBytes(bytes);
      await expectLater(
          getBookMetadata(file), throwsA(KindleImportError.unsupported));
      for (final compression in [1, 2, 17480]) {
        header.setUint16(88, compression);
        await file.writeAsBytes(bytes);
        await checkKindleFile(file);
      }
      expect(await file.readAsBytes(), bytes);
    });
  }
}
