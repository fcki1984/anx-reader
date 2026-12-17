import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/services.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/book_notes_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Notes extends BookNotesController {
  List<BookNote> posts = [];

  @override
  Future<BookNotesState> build(Book book) async {
    const sort =
        NotesSortMode(field: NotesSortField.cfi, direction: SortDirection.asc);
    return BookNotesState(
        book: book,
        allNotes: posts,
        visibleNotes: posts.take(1).toList(),
        viewSortMode: sort,
        exportSortMode: sort,
        showBookmarks: true,
        enabledTypeColors: NoteFilterDefaults.initialTypeColorSelection(),
        selectedNoteIds: {if (posts.isNotEmpty) 1});
  }
}

void main() {
  testWidgets('copy one reply without changing discussion selection',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final book = Book.mock().copyWith(title: '河岸日记', author: '许闻');
    BookNote post(int id, String type, String body) => BookNote(
        id: id,
        bookId: book.id,
        chapter: '第二章',
        content: '船已经靠岸。',
        cfi: 'epubcfi(/6/4!/4/2:5)',
        type: 'thought:v1:$type',
        color: '408675',
        readerNote: body,
        updateTime: DateTime(2026, 2, id));
    final posts = [
      post(1, 'user:root', '两处都写到钟声。她在等谁？'),
      post(2, 'ai:reply:root', '前一处是抵达，后一处是等待。'),
      post(3, 'user:follow:reply', '我倒觉得两个人都在等。'),
    ];
    await t.pumpWidget(ProviderScope(
      overrides: [
        bookNotesControllerProvider(book)
            .overrideWith(() => _Notes()..posts = posts)
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: BookNotesPage(book: book, numberOfNotes: 3, isMobile: true),
      ),
    ));
    await t.pumpAndSettle();
    AnxToast.fToast.init(t.element(find.byType(BookNotesPage)));
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.tap(find.byIcon(Icons.ios_share));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('3 / 3'));
    await t.pumpAndSettle();
    for (final post in [posts.first, posts.last]) {
      final tile = find.widgetWithText(CheckboxListTile, post.readerNote!);
      await t.ensureVisible(tile);
      await t.tap(tile);
      await t.pumpAndSettle();
    }
    await t.ensureVisible(find.text('Copy'));
    await t.tap(find.text('Copy'));
    await t.pumpAndSettle();
    expect(copied, contains(posts[1].readerNote!));
    expect(copied, isNot(contains(posts.first.readerNote!)));
    expect(copied, isNot(contains(posts.last.readerNote!)));
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.ios_share));
    await t.pumpAndSettle();
    expect(find.textContaining('3 / 3'), findsOneWidget);
  });

  testWidgets(
      'the existing small-screen export sheet keeps all formats and sort controls',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await tester.binding.setSurfaceSize(const Size(320, 460));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final book = Book.mock();
    await tester.pumpWidget(ProviderScope(
      overrides: [bookNotesControllerProvider(book).overrideWith(_Notes.new)],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: BookNotesPage(book: book, numberOfNotes: 0, isMobile: true),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    expect(find.text('AI Digest'), findsNothing);
    expect(find.byIcon(Icons.auto_awesome_outlined), findsNothing);
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    for (final label in ['Copy', 'Markdown', 'TXT', 'CSV', 'JSON']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byType(Switch), findsOneWidget);
    await tester.tap(find.text('By time'));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsNothing);
    expect(Prefs().notesExportSortFieldPref, NotesSortField.createdTime);
    await tester.tap(find.text('By time'));
    await tester.pumpAndSettle();
    expect(Prefs().notesExportSortDirectionPref, SortDirection.desc);
    await tester.tap(find.widgetWithText(OutlinedButton, 'By chapter'));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
