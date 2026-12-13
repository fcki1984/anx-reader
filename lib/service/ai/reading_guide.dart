import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';

/// Notes are only shown locally. Requests carry the indexed passage under a
/// selected note, never the reader's comment or the question marker.
typedef GuideMaterial = ({
  List<BookPassage> passages,
  Map<BookNote, BookPassage> notes,
  bool notesUnavailable,
});

typedef GuideRequest = ({
  ReadingTask task,
  PassageScope scope,
  String question,
  String input,
  List<BookPassage> passages,
  String? highlight,
});

Future<GuideMaterial> loadGuide(Book book, String locator, PassageScope scope,
    {String? selection}) async {
  if (selection != null) {
    final p = await BookIndex.instance.selection(book, locator, selection);
    return (
      passages: [if (p != null) p],
      notes: <BookNote, BookPassage>{},
      notesUnavailable: false
    );
  }
  final notes = <int, BookNote>{};
  var unavailable = false;
  if (scope != PassageScope.whole && !book.isPdf) {
    try {
      final rows = await bookNoteDao.selectBookNotesByBookId(book.id);
      for (final n in rows) {
        if (n.id == null || n.readerNote?.trim().isNotEmpty != true) continue;
        notes[n.id!] = n;
        if (notes.length == 32) break;
      }
    } catch (_) {
      unavailable = true;
    }
  }
  final data = await BookIndex.instance.guideContext(
      book, locator, scope, anchors: [
    for (final n in notes.values) (id: n.id!, locator: n.cfi, text: n.content)
  ]);
  return (
    passages: data.passages,
    notes: {
      for (final e in data.marked.entries) notes[e.key]!: e.value,
    },
    notesUnavailable: unavailable
  );
}

Future<List<BookPassage>> guideSources(
    Book book, String locator, GuideRequest request) async {
  if (request.passages.isEmpty) return [];
  final extra = request.highlight != null || request.input.isEmpty
      ? const <BookPassage>[]
      : await BookIndex.instance.search(book, request.input,
          scope: request.scope, locator: locator, limit: 3);
  final seen = <String>{};
  final ordered = request.task == ReadingTask.plan
      ? [...request.passages.take(1), ...extra, ...request.passages.skip(1)]
      : [...request.passages, ...extra];
  return [
    for (final p in ordered)
      if (seen.add(p.locator)) p
  ].take(8).toList();
}

Future<BookNote> saveRetelling(
    Book book, BookPassage passage, BookNote? focus, String draft,
    {AiReadingQuoteContext? selection}) async {
  final text = draft.trim();
  if (book.isPdf ||
      text.isEmpty ||
      focus != null && focus.bookId != book.id ||
      selection != null && selection.bookId != book.id) {
    throw ArgumentError('An EPUB passage and a retelling are required');
  }
  if (focus != null && ReadingQuestion.isQuestion(focus)) {
    return ReadingQuestion.reflect(focus, text);
  }
  return editSelectionNote(
      selection ??
          AiReadingQuoteContext(
            bookId: book.id,
            cfi: focus?.cfi ?? passage.locator,
            selectedText: focus?.content ?? passage.text,
            chapterTitle: focus?.chapter ?? passage.chapter,
          ), (latest) {
    if (focus != null && latest.id != focus.id) {
      throw StateError('Note changed');
    }
    final old = latest.readerNote ?? '';
    if (old == text || old.endsWith('\n$text')) return old;
    return old.trim().isEmpty ? text : '$old\n\n$text';
  });
}
