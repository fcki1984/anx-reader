import 'book_records_input.dart';

enum NoteSearchKind {
  annotations,
  highlights,
  notes,
  thoughts,
  discussion,
  all
}

class NotesSearchInput extends BookRecordsInput {
  const NotesSearchInput({
    this.keyword,
    this.chapter,
    this.kind = NoteSearchKind.annotations,
    this.threadNoteId,
    super.bookId,
    super.library,
    super.from,
    super.to,
    super.limit,
    super.offset,
  });
  final String? keyword, chapter;
  final NoteSearchKind kind;
  final int? threadNoteId;

  factory NotesSearchInput.fromJson(Map<String, dynamic> json) {
    final parsed = BookRecordsInput.parse(json,
        extra: const {'keyword', 'chapter', 'kind', 'thread_note_id'});
    final thread = json['thread_note_id'] as int?;
    final kind = NoteSearchKind.values.byName(json['kind'] as String? ??
        (thread == null ? 'annotations' : 'discussion'));
    if (thread != null &&
        (thread <= 0 ||
            kind != NoteSearchKind.discussion ||
            parsed.library ||
            ['chapter', 'keyword', 'from', 'to'].any(json.containsKey))) {
      throw const FormatException(
          'Open one thread by note id without other filters.');
    }
    return NotesSearchInput(
        bookId: parsed.bookId,
        library: parsed.library,
        from: parsed.from,
        to: parsed.to,
        limit: parsed.limit,
        offset: parsed.offset,
        keyword: (json['keyword'] as String?)?.trim(),
        chapter: (json['chapter'] as String?)?.trim(),
        kind: kind,
        threadNoteId: thread);
  }

  int resolvedLimit([int fallback = 10]) => (limit ?? fallback).clamp(1, 50);
}
