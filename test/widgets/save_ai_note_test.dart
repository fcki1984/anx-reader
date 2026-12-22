import 'dart:async';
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
import 'package:anx_reader/widgets/ai/save_ai_note_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late int a, b;
  final time = DateTime(2026, 2, 1, 21, 20);
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('book-append-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    Future<int> seed(String n) => bookDao.save(Book.mock()
        .copyWith(id: -1, title: 'Example book', filePath: '$n.epub'));
    a = await seed('a');
    b = await seed('b');
    expect(a, isNot(b));
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  testWidgets(
      'saving shows the actual book and chapter and protects a concurrent edit',
      (t) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final id = await t.runAsync(() => bookNoteDao.save(BookNote(
        bookId: a,
        content: 'anchor',
        cfi: 'append-me',
        chapter: 'Chapter 8',
        type: 'highlight',
        color: 'ffe000',
        readerNote: 'earlier note',
        updateTime: time)));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(body: Consumer(builder: (_, __, ___) => const SizedBox())),
    )));
    await t.pumpAndSettle();
    final ctx = t.element(find.byType(Consumer));
    final ref = ctx as WidgetRef;
    final l = L10n.of(ctx);
    Future<void> open(int target) async {
      await t.runAsync(() async {
        unawaited(showSaveAiReplyToNoteSheet(
            context: ctx,
            ref: ref,
            aiReplyText: 'answer',
            quoteContext: AiReadingQuoteContext(
                bookId: target,
                bookTitle: 'Example book',
                existingNoteId: id,
                chapterTitle: 'Chapter 1',
                cfi: 'append-me')));
        for (var i = 0;
            i < 50 && find.byType(BottomSheet).evaluate().isEmpty;
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await t.pump();
        }
      });
      await t.pumpAndSettle();
      expect(find.textContaining('Example book'), findsOneWidget);
    }

    await open(b);
    expect(find.textContaining(l.aiNoteNew), findsOneWidget);
    expect(find.text('earlier note'), findsNothing);
    Navigator.of(ctx).pop();
    await t.pumpAndSettle();
    await open(a);
    expect(find.text('Chapter 8 · ${l.aiNoteExisting}'), findsOneWidget);
    expect(find.text('earlier note'), findsOneWidget);
    await t.runAsync(() async {
      final current = await bookNoteDao.selectBookNoteById(id!);
      await bookNoteDao.updateBookNoteById(
          current..readerNote = 'changed on another device');
    });
    await t.ensureVisible(find.text(l.commonSave));
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonSave));
    await t.runAsync(() async {
      for (var i = 0;
          i < 50 && find.text(l.aiNoteAppendChanged).evaluate().isEmpty;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await t.pump();
      }
      expect((await bookNoteDao.selectBookNoteById(id!)).readerNote,
          'changed on another device');
    });
    await t.pumpAndSettle();
    expect(find.text(l.aiNoteAppendChanged), findsOneWidget);
    expect(find.text('answer'), findsOneWidget);
    await t.tap(find.text(l.aiSaveAsNewNote));
    await t.pumpAndSettle();
    expect(find.textContaining(l.aiNoteNew), findsOneWidget);
    expect(t.takeException(), isNull);
    Navigator.of(ctx).pop();
    await t.pumpAndSettle();
  });
}
