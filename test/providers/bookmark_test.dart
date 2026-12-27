import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('toolbar and list remove only the chosen bookmark in the current book',
      () async {
    final root = await Directory.systemTemp.createTemp('reader-bookmarks');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await Directory('${root.path}/databases').create();
    await initBasePath();
    final db = await DBHelper().initDB();
    final now = DateTime.now();
    const first = 'epubcfi(/6/4!/4/2/1:8)';
    const second = 'epubcfi(/6/4!/4/2/1:18)';
    final mark = BookmarkModel(
      bookId: 7,
      content: 'Synthetic',
      cfi: first,
      chapter: 'Two',
      percentage: 0.25,
      createTime: now,
      updateTime: now,
    );
    final secondId = await db.insert(
        'tb_notes', mark.copyWith(cfi: second, percentage: 0.26).toMap());
    await db.insert('tb_notes', mark.toMap());
    final otherBook =
        await db.insert('tb_notes', mark.copyWith(bookId: 8).toMap());
    final highlight = await db.insert('tb_notes', {
      ...mark.toMap(),
      'type': 'highlight',
      'color': '66CCFF',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final provider = BookmarkProvider(7);
    final actions = container.read(provider.notifier);
    // A user can tap the toolbar before opening the list.
    await actions.removeBookmark(cfi: first);
    expect((await container.read(provider.future)).single.id, secondId);
    await actions.removeBookmark(id: secondId);
    expect(await container.read(provider.future), isEmpty);
    expect((await db.query('tb_notes')).map((row) => row['id']),
        unorderedEquals([otherBook, highlight]));

    final saved = await actions.addBookmark(mark);
    await db.update('tb_notes', {'cfi': second},
        where: 'id = ?', whereArgs: [saved.id]);
    // A stale row id after a sync must not remove the replacement.
    await actions.removeBookmark(id: saved.id);
    expect((await container.read(provider.future)).single.cfi, second);
    expect(
        (await db.query('tb_notes', where: 'id = ?', whereArgs: [saved.id]))
            .single['cfi'],
        second);
  });
}
