import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book_note.dart';

/// Reuse an existing highlight when automatically marking a selection.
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

/// Preserve the prefix of older question notes when displaying or editing them.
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
}
