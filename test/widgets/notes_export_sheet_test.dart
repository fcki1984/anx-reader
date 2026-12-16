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
  @override
  Future<BookNotesState> build(Book book) async {
    const sort =
        NotesSortMode(field: NotesSortField.cfi, direction: SortDirection.asc);
    return BookNotesState(
        book: book,
        allNotes: [],
        visibleNotes: [],
        viewSortMode: sort,
        exportSortMode: sort,
        showBookmarks: true,
        enabledTypeColors: NoteFilterDefaults.initialTypeColorSelection(),
        selectedNoteIds: {});
  }
}

void main() {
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
