import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_prompts.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/tools/current_notes_digest_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/notes_repository.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Notes extends NotesRepository {
  final List<NoteSearchResult> rows = [];
  final List<int?> books = [];
  void Function()? duringQuery;

  @override
  Future<List<NoteSearchResult>> searchNotes({
    String? keyword,
    int? bookId,
    DateTime? from,
    DateTime? to,
    int limit = 10,
  }) async {
    books.add(bookId);
    duringQuery?.call();
    return rows.take(limit).toList();
  }
}

NoteSearchResult _row(int id, {int book = 1, String text = 'excerpt'}) =>
    NoteSearchResult(
      book: Book.mock().copyWith(id: book),
      note: BookNote(
          id: id,
          bookId: book,
          content: text,
          readerNote: 'idea $id',
          chapter: id.isOdd ? 'First' : 'Second',
          cfi: 'private position',
          type: 'highlight',
          color: '',
          updateTime: DateTime.now()),
    );

void main() {
  late WidgetRef ref;
  late _Notes notes;
  void open(int id) => ref
      .read(currentReadingProvider.notifier)
      .start(CurrentReadingState(book: Book.mock().copyWith(id: id)));
  Future<CurrentNotesDigestTool> setup(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().enabledAiToolIds = ['notes_search', 'current_notes_digest'];
    Prefs().saveAiPrompt(AiPrompts.notesDigest, 'Use my style');
    await tester.pumpWidget(
        ProviderScope(child: Consumer(builder: (_, widgetRef, child) {
      ref = widgetRef;
      return const SizedBox.shrink();
    })));
    open(1);
    notes = _Notes();
    return CurrentNotesDigestTool(ref, repository: notes);
  }

  testWidgets(
      'groups source numbers, highlights and ideas without exposing locations',
      (tester) async {
    final digest = await setup(tester);
    notes.rows.addAll([_row(11), _row(12), _row(13)]);
    final raw = await digest.tool.invoke(<String, dynamic>{}) as String;
    final result = jsonDecode(raw)['data'];
    expect(notes.books, [1]);
    expect(raw, isNot(contains('private position')));
    expect(result['bookId'], 1);
    expect(result['instructions'], 'Use my style');
    expect(result['truncated'], false);
    expect(result['chapters'], hasLength(2));
    final first = result['chapters'][0];
    expect(first['chapter'], 'First');
    expect(first['notes'], [
      {
        'source': 1,
        'noteId': 11,
        'highlight': 'excerpt',
        'readerNote': 'idea 11'
      },
      {
        'source': 3,
        'noteId': 13,
        'highlight': 'excerpt',
        'readerNote': 'idea 13'
      },
    ]);
    expect(result['chapters'][1]['notes'][0]['source'], 2);
  });

  testWidgets('neither an argument nor a newly opened book changes scope',
      (tester) async {
    final digest = await setup(tester);
    await expectLater(digest.run({'book_id': 2}), throwsArgumentError);
    open(2);
    await expectLater(digest.run({}), throwsStateError);
    ref.read(currentReadingProvider.notifier).finish();
    final closed = CurrentNotesDigestTool(ref, repository: notes);
    open(1);
    await expectLater(closed.run({}), throwsStateError);
    expect(notes.books, isEmpty);
    notes.rows.add(_row(1, book: 2));
    await expectLater(digest.run({}), throwsStateError);
    notes.rows.clear();
    notes.duringQuery = () => open(2);
    await expectLater(digest.run({}), throwsStateError);
  });

  testWidgets('checks both permissions before and after the query',
      (tester) async {
    final digest = await setup(tester);
    for (final id in ['notes_search', 'current_notes_digest']) {
      Prefs().enabledAiToolIds = [id];
      await expectLater(digest.run({}), throwsStateError);
    }
    expect(notes.books, isEmpty);
    Prefs().enabledAiToolIds = ['notes_search', 'current_notes_digest'];
    notes.duringQuery = () => Prefs().enabledAiToolIds = [];
    await expectLater(digest.run({}), throwsStateError);
    expect(notes.books, [1]);
  });

  testWidgets('reports empty results, count and escaped JSON limits',
      (tester) async {
    final digest = await setup(tester);
    final empty = await digest.run({});
    expect(empty['message'], contains('No notes'));
    expect(empty['chapters'], isEmpty);
    notes.rows.addAll(List.generate(50, (i) => _row(i)));
    expect((await digest.run({}))['truncated'], isFalse);
    notes.rows.add(_row(51));
    expect((await digest.run({}))['truncated'], isTrue);
    notes.rows.clear();
    notes.rows.addAll(List.generate(40, (i) => _row(i, text: 'a\n' * 600)));
    final raw = await digest.tool.invoke(<String, dynamic>{}) as String;
    expect(raw.length, lessThanOrEqualTo(24000));
    final result = jsonDecode(raw)['data'];
    expect(result['truncated'], isTrue);
    expect(result['chapters'][0]['notes'], isNotEmpty);
    expect(result['chapters'][0]['notes'].length, lessThan(20));
  });
}
