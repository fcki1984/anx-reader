enum PassageScope { whole, chapter, read }

class BookPassage {
  const BookPassage({
    required this.text,
    required this.chapter,
    required this.locator,
    this.chapterId,
    this.id,
  });

  final String text;
  final String chapter;

  /// EPUB chapter boundary CFI or PDF page, independent of display titles.
  final String? chapterId;
  final String locator;
  final int? id;
}
