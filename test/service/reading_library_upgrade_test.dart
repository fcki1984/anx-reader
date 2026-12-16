import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'Restore a v6 library, add two thoughts, then reopen without losing legacy data',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('reader_v6_');
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await initBasePath();
    final dir =
        await Directory(await getAnxDataBasesPath()).create(recursive: true);
    const anchor = 'epubcfi(/6/2!/4/2:5)';
    final backup = File('${root.path}/backup.db');
    final db = await databaseFactory.openDatabase(backup.path,
        options: OpenDatabaseOptions(
            version: 6,
            onCreate: (db, version) async {
              for (final sql in [
                createBookSQL,
                createNoteSQL,
                createThemeSQL,
                createStyleSQL,
                createReadingTimeSQL,
                'ALTER TABLE tb_books ADD COLUMN rating REAL',
                'ALTER TABLE tb_books ADD COLUMN group_id INTEGER',
                'ALTER TABLE tb_notes ADD COLUMN reader_note TEXT'
              ]) {
                await db.execute(sql);
              }
              await db.insert('tb_books', {
                'id': 1,
                'title': 'Sample',
                'file_path': 'file/sample.epub',
                'group_id': 5,
                'reading_percentage': .46,
                'last_read_position': anchor
              });
              await db.insert('tb_notes', {
                'book_id': 1,
                'type': 'highlight',
                'cfi': anchor,
                'reader_note': 'Legacy comment',
                'content': 'Sample',
                'update_time': '2025-01-01'
              });
              await db.insert('tb_styles', {'font_size': 20.0});
            }));
    await db.close();
    final original = await backup.readAsBytes();
    await backup.copy('${dir.path}/app_database.db');
    final upgraded = await DBHelper().initDB();
    expect(await upgraded.getVersion(), currentDbVersion);
    for (final text in ['one', 'two']) {
      await bookNoteDao.addThought(
          bookId: 1, cfi: anchor, chapter: 'A', content: 'Sample', text: text);
    }
    await DBHelper.close();
    final reopened = await DBHelper().initDB();
    final book = (await reopened.query('tb_books')).single;
    expect(book['file_path'], 'file/sample.epub');
    expect(book['reading_percentage'], .46);
    expect(book['last_read_position'], anchor);
    expect(book['group_id'], 5);
    expect(await reopened.query('tb_groups', where: 'id = 5'), hasLength(1));
    expect((await reopened.query('tb_styles')).single['font_size'], 20);
    final notes =
        await bookNoteDao.selectBookNotesByBookId(1, includeThoughts: true);
    expect(notes.map((n) => n.readerNote),
        unorderedEquals(['Legacy comment', 'one', 'two']));
    expect(notes.where((n) => n.isThought), hasLength(2));

    // Rehearse reverting an upgrade with a copy of the pre-upgrade backup.
    // A restore replaces the working library, including newly written notes.
    final extracted = Directory('${root.path}/extracted');
    final dbCopy = File('${extracted.path}/databases/app_database.db');
    await dbCopy.parent.create(recursive: true);
    await backup.copy(dbCopy.path);
    final savedFile = File('${extracted.path}/file/sample.epub');
    await savedFile.parent.create(recursive: true);
    await savedFile.writeAsString('pre-upgrade file');
    final liveFile = File(getBasePath('file/sample.epub'));
    await liveFile.writeAsString('modified file');
    await BackupRestoreService.restoreFromExtractedDir(
      extractedDir: extracted,
      documentsDir: root,
      databasesDir: dir,
      closeDatabase: () => DBHelper.close(),
      openAndVerifyDatabase: () async {
        expect(await (await DBHelper().initDB()).getVersion(), currentDbVersion);
      },
    );
    await DBHelper.close();
    final restored = await DBHelper().initDB();
    final restoredBook = (await restored.query('tb_books')).single;
    expect(restoredBook['last_read_position'], anchor);
    expect(restoredBook['reading_percentage'], .46);
    expect(restoredBook['group_id'], 5);
    expect((await restored.query('tb_styles')).single['font_size'], 20);
    final restoredNotes =
        await bookNoteDao.selectBookNotesByBookId(1, includeThoughts: true);
    expect(restoredNotes.single.readerNote, 'Legacy comment');
    expect(await liveFile.readAsString(), 'pre-upgrade file');
    expect(await backup.readAsBytes(), original);
  });
}
