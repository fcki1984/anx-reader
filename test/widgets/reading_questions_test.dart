import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/reading_questions.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _old = AiReadingQuoteContext(
  bookId: 1,
  cfi: 'epubcfi(/6/4!/4/2:5)',
  selectedText: 'Keep reading.',
  chapterTitle: 'Chapter 4',
);
const _current = AiReadingQuoteContext(
  bookId: 1,
  cfi: 'epubcfi(/6/6!/4/2:3)',
  selectedText: 'Ask questions.',
);

class _Reader extends ReadingPage {
  _Reader()
      : super(
          key: readingPageKey,
          book: Book.mock().copyWith(filePath: 'reading.epub'),
          initialThemes: const [],
        );

  @override
  ConsumerState<ReadingPage> createState() => _ReaderState();
}

// Capture the reader handoff without starting a platform WebView.
class _ReaderState extends ConsumerState<ReadingPage>
    implements ReadingPageState {
  String? opened;
  ({BookNote note, AiReadingQuoteContext current})? compared;

  @override
  void openReadingQuestion(BookNote note) => opened = note.cfi;

  @override
  Future<void> findInBook({
    ({BookNote note, AiReadingQuoteContext current})? comparison,
  }) async =>
      compared = comparison;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(children: [
          TextButton(
              onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (_) => ReadingQuestionsButton(book: widget.book)),
              child: const Text('Ask')),
          TextButton(
              onPressed: () =>
                  showReadingQuestions(context, widget.book, current: _current),
              child: const Text('Selection')),
        ]),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<_ReaderState> _show(WidgetTester tester) async {
  await tester.pumpWidget(ProviderScope(
    child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: _Reader(),
    ),
  ));
  await tester.pumpAndSettle();
  return readingPageKey.currentState! as _ReaderState;
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  // SQLite responds on a real isolate outside the widget test's fake clock.
  // Wait for queued reads and writes, including the refresh after a save.
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 350));
    await tester.runAsync(() => ReadingQuestion.list(1));
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final root = await Directory.systemTemp.createTemp('anx_questions_');
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
  });

  testWidgets('empty state shows how to leave a question', (tester) async {
    await _show(tester);
    await _tap(tester, 'Ask');
    await _tap(tester, 'Questions · 0');
    expect(find.textContaining('Flag question'), findsOneWidget);
  });

  testWidgets(
      'a reflection does not resolve a question, and opening is explicit',
      (tester) async {
    await tester.runAsync(() => ReadingQuestion.remember(_old));
    final reader = await _show(tester);
    await _tap(tester, 'Ask');
    await _tap(tester, 'Questions · 1');
    expect(find.text('Chapter 4'), findsOneWidget);
    expect(find.text('Keep reading.'), findsOneWidget);
    expect(find.text('Compare with this passage'), findsNothing);
    await _tap(tester, 'My understanding');
    await tester.enterText(find.byType(TextField), 'Defer the answer.');
    await _tap(tester, 'Save');
    expect(find.text('Defer the answer.'), findsOneWidget);
    await _tap(tester, 'Mark as resolved');
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    await _tap(tester, 'Questions · 0');
    await _tap(tester, 'Reopen');
    expect(find.text('Mark as resolved'), findsOneWidget);
    expect(reader.opened, isNull);
    await _tap(tester, 'Go to source');
    expect(reader.opened, _old.cfi);
    expect(find.byType(ReadingQuestionsButton), findsNothing);
    final notes = await tester.runAsync(() => ReadingQuestion.list(1));
    expect(ReadingQuestion.isResolved(notes!.single), isFalse);
    expect(ReadingQuestion.text(notes.single), 'Defer the answer.');
  });

  testWidgets('review both marks offline and reflect on just the old question',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final note = await tester.runAsync(() => ReadingQuestion.remember(_old));
    await tester.runAsync(() => ReadingQuestion.remember(_current));
    final reader = await _show(tester);
    showBookLookup(reader.context, reader.widget.book,
        onOpen: (_) => fail("unexpected jump"),
        comparison: (note: note!, current: _current));
    await tester.pumpAndSettle();
    expect(find.text('Keep reading.'), findsOneWidget);
    expect(find.text('Ask questions.'), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNothing);
    await tester.ensureVisible(find.text('My understanding'));
    await _tap(tester, 'My understanding');
    expect(find.text('Ask questions.'),
        findsOneWidget); // Only on the underlying comparison sheet.
    expect(find.text('Keep reading.'), findsNWidgets(2));
    await tester.enterText(find.byType(TextField).last, 'A tentative reading.');
    await _tap(tester, 'Save');
    expect(find.text('A tentative reading.'), findsOneWidget);
    final notes = await tester.runAsync(() => ReadingQuestion.list(1));
    expect(ReadingQuestion.text(notes!.singleWhere((n) => n.id == note.id)),
        'A tentative reading.');
    expect(notes.any(ReadingQuestion.isResolved), isFalse);
    expect(reader.opened, isNull);
  });

  testWidgets('filter questions by status and chapter without modifying notes',
      (tester) async {
    await tester.runAsync(() async {
      final marked = await ReadingQuestion.remember(_old);
      await ReadingQuestion.resolve(marked, true);
      await ReadingQuestion.remember(_current);
    });
    await _show(tester);
    await _tap(tester, 'Selection');
    await _tap(tester, 'Open');
    expect(find.text('Keep reading.'), findsNothing);
    expect(find.text('Ask questions.'), findsOneWidget);
    await _tap(tester, 'Resolved');
    expect(find.text('Keep reading.'), findsOneWidget);
    expect(find.text('Ask questions.'), findsNothing);
    await _tap(tester, 'All');
    await tester.enterText(find.byType(TextFormField), 'chapter 4');
    await tester.pumpAndSettle();
    expect(find.text('Keep reading.'), findsOneWidget);
    expect(find.text('Ask questions.'), findsNothing);
  });

  testWidgets('compare passes distinct anchors without navigating',
      (tester) async {
    await tester.runAsync(() async {
      await ReadingQuestion.remember(_old);
      await ReadingQuestion.remember(_current);
      await ReadingQuestion.remember(
          _old.copyWith(bookId: 2, selectedText: 'Other book'));
    });
    final reader = await _show(tester);
    await _tap(tester, 'Selection');
    expect(find.text('Other book'), findsNothing);
    expect(reader.compared, isNull);
    await _tap(tester, 'Compare with this passage');
    expect(reader.compared!.note.cfi, _old.cfi);
    expect(reader.compared!.current, same(_current));
    expect(reader.opened, isNull);
    expect(find.byType(CloseButton), findsNothing);
  });
}
