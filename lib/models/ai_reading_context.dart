import 'dart:typed_data';

/// Active scope mode toggled by the user in the AI reading bar.
enum AiContextScope {
  free,
  currentChapter,
  bookNotes,
}

/// Structured quote / screenshot context carried from EPUB or PDF selection
/// into the AI chat workspace so the user sees a clean quote card and one-tap
/// contextual reading actions instead of raw text dumped into a blank input.
class AiReadingQuoteContext {
  const AiReadingQuoteContext({
    this.selectedText,
    this.imageBytes,
    this.bookId,
    this.bookTitle,
    this.chapterTitle,
    this.cfi,
    this.pageNumber,
    this.existingNoteId,
    this.quickResult,
  });

  final String? selectedText;
  final Uint8List? imageBytes;
  final int? bookId;
  final String? bookTitle;
  final String? chapterTitle;
  final String? cfi;
  final int? pageNumber;
  final int? existingNoteId;
  // Temporary reference supplied by the reader. Never restore this as a model turn.
  final String? quickResult;
  bool get hasResult => quickResult?.trim().isNotEmpty == true;

  bool get hasText => selectedText != null && selectedText!.trim().isNotEmpty;
  bool get hasImage => imageBytes != null && imageBytes!.isNotEmpty;
  bool get isEmpty => !hasText && !hasImage && !hasResult;

  String get locationLabel {
    final parts = <String>[];
    if (bookTitle != null && bookTitle!.trim().isNotEmpty) {
      parts.add(bookTitle!.trim());
    }
    if (chapterTitle != null && chapterTitle!.trim().isNotEmpty) {
      parts.add(chapterTitle!.trim());
    } else if (pageNumber != null && pageNumber! > 0) {
      parts.add('Page $pageNumber');
    }
    return parts.join(' · ');
  }

  /// Wraps a user instruction with the quoted passage metadata cleanly.
  String buildPromptEnvelope(String instruction) {
    final trimmedInstruction = instruction.trim();
    final buffer = StringBuffer();
    // Keep every line inside its quote, including old Mac line endings.
    // Automatic memory skips quoted lines and the single metadata header.
    if (locationLabel.isNotEmpty) {
      final label = locationLabel.replaceAll(RegExp(r'[\r\n]+'), ' ');
      buffer.writeln('[$label]');
    }
    for (final reference in [
      if (hasText) selectedText!,
      if (hasResult) quickResult!
    ]) {
      final quoted = reference.trim().replaceAll(RegExp(r'\r\n?|\n'), '\n> ');
      buffer.writeln('> $quoted');
      buffer.writeln();
    }
    if (trimmedInstruction.isNotEmpty) {
      buffer.write(trimmedInstruction);
    }
    return buffer.toString().trim();
  }

  AiReadingQuoteContext copyWith({
    String? selectedText,
    Uint8List? imageBytes,
    int? bookId,
    String? bookTitle,
    String? chapterTitle,
    String? cfi,
    int? pageNumber,
    int? existingNoteId,
    bool clearResult = false,
    bool clearText = false,
    bool clearImage = false,
  }) {
    return AiReadingQuoteContext(
      selectedText: clearText ? null : selectedText ?? this.selectedText,
      imageBytes: clearImage ? null : (imageBytes ?? this.imageBytes),
      bookId: bookId ?? this.bookId,
      bookTitle: bookTitle ?? this.bookTitle,
      chapterTitle: chapterTitle ?? this.chapterTitle,
      cfi: cfi ?? this.cfi,
      pageNumber: pageNumber ?? this.pageNumber,
      existingNoteId: existingNoteId ?? this.existingNoteId,
      quickResult: clearResult ? null : quickResult,
    );
  }
}
