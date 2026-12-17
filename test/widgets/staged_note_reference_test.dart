import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const cfi = 'epubcfi(/6/2!/4/2:5)';
  const otherCfi = 'epubcfi(/6/4!/4/2:5)';
  final book = Book.mock().copyWith(id: -1, title: '旧城', md5: 'a');
  final other = Book.mock().copyWith(id: -1, title: '新城', md5: 'b');
  late Directory root;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader_staging_');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book.id = await bookDao.save(book);
    other.id = await bookDao.save(other);
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  tearDown(() {
    for (final item in stagedNoteReferences) {
      removeStagedNoteReference(item);
    }
  });

  Future<BuildContext> mount(WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('zh', 'CN'),
        home: Scaffold(body: SizedBox(key: ValueKey('host'))),
      ),
    ));
    await tester.pumpAndSettle();
    return tester.element(find.byKey(const ValueKey('host')));
  }

  void stage(BuildContext context, Book b, String location, String text) {
    stageNoteReference(context, b,
        AiReadingQuoteContext(bookId: b.id, cfi: location, selectedText: text));
  }

  testWidgets(
      'staging is ordered by edition and location, undo restores a replacement',
      (tester) async {
    final ctx = await mount(tester);
    final prefs = Prefs().prefs.getKeys();
    stage(ctx, book, cfi, '甲');
    await tester.pumpAndSettle();
    stage(ctx, other, cfi, '乙');
    await tester.pumpAndSettle();
    stage(ctx, book, otherCfi, '丙');
    await tester.pumpAndSettle();
    final saved = stagedNoteReferences;
    expect(saved.map((p) => p.content), ['丙', '乙', '甲']);
    expect(saved.clear, throwsUnsupportedError);
    stage(ctx, book.copyWith(id: 99), cfi, '甲新');
    await tester.pumpAndSettle();
    expect(stagedNoteReferences.map((p) => p.content), ['甲新', '丙', '乙']);
    expect(saved.last.content, '甲');
    await tester.tap(find.text(L10n.of(ctx).commonUndo));
    await tester.pumpAndSettle();
    expect(stagedNoteReferences, saved);
    removeStagedNoteReference(NoteReference.fromJson(saved[1].toJson())!);
    expect(stagedNoteReferences.map((p) => p.content), ['丙', '甲']);
    stage(ctx, other, cfi, '');
    stage(ctx, other, '', '不可用');
    stageNoteReference(ctx, other,
        AiReadingQuoteContext(bookId: book.id, cfi: cfi, selectedText: '错误书籍'));
    expect(stagedNoteReferences.map((p) => p.content), ['丙', '甲']);
    expect(Prefs().prefs.getKeys(), prefs);
    final notes = await tester.runAsync(
        () => bookNoteDao.searchBookNotesAdvanced(includeThoughts: true));
    expect(notes, isEmpty);
  });

  testWidgets(
      'the picker previews without navigation and removes only temporary copies',
      (tester) async {
    final ctx = await mount(tester);
    final l = L10n.of(ctx);
    await tester.runAsync(() async {
      await bookNoteDao.save(BookNote(
          bookId: other.id,
          cfi: cfi,
          chapter: '街市',
          content: '原有划线',
          type: 'highlight',
          color: 'ff0099',
          updateTime: DateTime.now()));
    });
    stage(ctx, book, cfi, '当前选文');
    stage(ctx, book, otherCfi, '同书另一章');
    stage(ctx, other, cfi, '跨书原文');
    await tester.pumpAndSettle();
    final picked = chooseNoteReference(ctx, book, cfi);
    await tester.pump();
    for (var i = 0;
        i < 30 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(find.text('当前选文'), findsNothing);
    expect(find.text('原有划线'), findsNothing);
    expect(find.text('跨书原文'), findsOneWidget);
    expect(find.text('同书另一章'), findsOneWidget);
    await tester.tap(find.byTooltip(l.thoughtOriginal).first);
    await tester.pumpAndSettle();
    expect(tester.widget<SelectableText>(find.byType(SelectableText)).data,
        '跨书原文');
    expect(find.byType(FilledButton), findsNothing);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(CloseButton)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l.commonRemove).first);
    for (var i = 0; i < 30 && find.text('原有划线').evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('原有划线'), findsOneWidget);
    expect(find.text('跨书原文'), findsNothing);
    expect(stagedNoteReferences.map((p) => p.content), ['同书另一章', '当前选文']);
    await tester.tap(find.text('同书另一章'));
    await tester.pumpAndSettle();
    expect((await picked)?.content, '同书另一章');
    expect(stagedNoteReferences, hasLength(2));
  });
}
