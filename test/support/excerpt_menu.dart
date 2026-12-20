import 'dart:convert';

import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Both the desktop widget suite and the Android app use the real discussion
/// menu and their own SQLite backend, including the localized action labels.
Future<void> verifyExcerptMenu(WidgetTester tester, Book book) async {
  const anchor = 'test:excerpt';
  final passage = AiReadingQuoteContext(
      bookId: book.id,
      bookTitle: book.title,
      selectedText: 'An idea',
      chapterTitle: 'A',
      cfi: anchor);
  Future<List<BookNote>> all() => bookNoteDao.selectBookNotesByBookId(book.id,
      includeThoughts: true, anchors: {anchor});
  final posts = (await tester.runAsync(() async => [
        for (var i = 0; i < 2; i++)
          await bookNoteDao.addThought(
              bookId: book.id,
              cfi: anchor,
              content: 'An idea',
              chapter: 'A',
              text: '我同意'),
      ]))!;
  Future<void> waitFor(Finder finder) async {
    for (int i = 0; i < 25 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    expect(finder, findsOneWidget);
  }

  Finder row(int n) => find.byKey(ValueKey('thought-post-${posts[n].id}'));
  Future<void> show(Locale locale) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: locale,
      home: Scaffold(body: ThoughtSheet(book: book, quote: passage)),
    )));
    await waitFor(row(1));
  }

  Future<void> choose(int n, String label) async {
    final button =
        find.descendant(of: row(n), matching: find.byIcon(Icons.more_horiz));
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await waitFor(find.byType(AlertDialog));
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextButton)));
    await tester.pumpAndSettle();
  }

  await show(const Locale('en'));
  await choose(1, 'Save to notes');
  await show(const Locale('zh', 'CN'));
  await choose(1, '查看笔记');
  await choose(0, '追加到已有笔记');
  await show(const Locale('zh', 'TW'));
  await choose(1, '檢視筆記');
  await choose(0, '檢視筆記');
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.runAsync(() async {
    for (final p in posts) {
      await bookNoteDao.changeThought(p, null);
    }
    final saved = (await all()).singleWhere((n) => n.cfi == anchor);
    expect(saved.readerNote, '[Me] 我同意\n\n[我] 我同意');
    expect((jsonDecode(saved.excerptSourcesJson!) as List).map((e) => e['id']),
        [posts.last.thoughtId, posts.first.thoughtId]);
    await bookNoteDao.deleteSelected([saved]);
  });
}
