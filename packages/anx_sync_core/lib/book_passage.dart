enum PassageScope { whole, chapter, read }

/// Approximate payload sizes exclude SQLite pages and the full-text index.
typedef BookIndexInfo = ({
  String fingerprint,
  int total,
  int bytes,
  Map<String, int> models,
});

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

typedef LiteralMatches = ({List<int> ids, BookPassage? first, Set<int> joined});
typedef SimilarPassage = ({BookPassage passage, double score});
typedef PassageContext = ({BookPassage passage, int result, bool before});
