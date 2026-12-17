import 'book_records_input.dart';

class ReadingHistoryInput extends BookRecordsInput {
  const ReadingHistoryInput(
      {super.bookId,
      super.library,
      super.from,
      super.to,
      super.limit,
      super.offset});

  factory ReadingHistoryInput.fromJson(Map<String, dynamic> json) {
    final parsed = BookRecordsInput.parse(json);
    return ReadingHistoryInput(
        bookId: parsed.bookId,
        library: parsed.library,
        from: parsed.from,
        to: parsed.to,
        limit: parsed.limit,
        offset: parsed.offset);
  }

  int resolvedLimit([int fallback = 20]) => (limit ?? fallback).clamp(1, 100);
}
