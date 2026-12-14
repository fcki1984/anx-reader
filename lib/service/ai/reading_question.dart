import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book_note.dart';

/// Use the same highlight for automatic marking, questions and inline replies.
Future<BookNote> editSelectionNote(
  AiReadingQuoteContext quote,
  String? Function(BookNote latest) edit,
) async {
  final bookId = quote.bookId;
  final cfi = quote.cfi;
  if (bookId == null || cfi == null || cfi.trim().isEmpty || !quote.hasText) {
    throw ArgumentError('A book, location and selected text are required');
  }
  return bookNoteDao.editReaderNote(
    bookId: bookId,
    cfi: cfi,
    create: () => BookNote(
      bookId: bookId,
      content: quote.selectedText!,
      cfi: cfi,
      chapter: quote.chapterTitle ?? '',
      type: Prefs().annotationType,
      color: Prefs().annotationColor,
      createTime: DateTime.now(),
      updateTime: DateTime.now(),
    ),
    edit: edit,
  );
}

/// Questions are ordinary reader notes with a visible, editable first line.
abstract final class ReadingQuestion {
  static const _open = '[?] Anx';
  static const _resolved = '[✓] Anx';
  static final _marker = RegExp(r'^\[[?✓]\] Anx(?=\r?\n|$)');

  static bool isQuestion(BookNote note) =>
      !note.isAiThought && _marker.hasMatch(note.readerNote ?? '');

  static bool isResolved(BookNote note) =>
      isQuestion(note) && note.readerNote!.startsWith(_resolved);

  static String text(BookNote note) {
    final raw = note.readerNote ?? '';
    if (!isQuestion(note)) return raw;
    final newline = raw.indexOf('\n');
    return newline < 0 ? '' : raw.substring(newline + 1);
  }

  static String withText(BookNote note, String text) {
    if (!isQuestion(note)) return text;
    return '${isResolved(note) ? _resolved : _open}\n$text';
  }

  static Future<void> mark(BookNote note) =>
      bookNoteDao.changeThought(note, '$_open\n${note.readerNote}');

  static Future<List<BookNote>> list(int bookId) async {
    final notes = await bookNoteDao.selectBookNotesByBookId(bookId,
        includeThoughts: true);
    return notes.where(isQuestion).toList();
  }

  static Future<BookNote> remember(
    AiReadingQuoteContext quote, {
    ({BookNote note, String text})? draft,
  }) =>
      editSelectionNote(quote, (latest) {
        // The reader may already be typing in the annotation editor.
        if (draft != null &&
            (draft.note.id != latest.id ||
                draft.note.readerNote != latest.readerNote)) {
          throw StateError('The annotation changed while editing');
        }
        final previous = draft?.text ?? latest.readerNote ?? '';
        if (_marker.hasMatch(previous)) return previous;
        return previous.isEmpty ? _open : '$_open\n$previous';
      });

  static Future<BookNote> _edit(
      BookNote note, String Function(String) change) async {
    if (note.isThought) {
      if (!isQuestion(note)) throw StateError('This question no longer exists');
      await bookNoteDao.changeThought(note, change(note.readerNote!));
      return bookNoteDao.selectBookNoteById(note.id!);
    }
    return bookNoteDao.editReaderNote(
      bookId: note.bookId,
      cfi: note.cfi,
      edit: (latest) {
        if (note.id != latest.id || !isQuestion(latest)) {
          throw StateError('This question no longer exists');
        }
        return change(latest.readerNote!);
      },
    );
  }

  static Future<BookNote> resolve(BookNote note, bool resolved) => _edit(
      note, (raw) => raw.replaceFirst(_marker, resolved ? _resolved : _open));

  static Future<BookNote> reflect(BookNote note, String text) =>
      _edit(note, (raw) {
        final addition = text.trim();
        if (addition.isEmpty || raw.endsWith('\n$addition')) return raw;
        return raw.contains('\n') ? '$raw\n\n$addition' : '$raw\n$addition';
      });
}
