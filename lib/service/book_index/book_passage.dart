class BookPassage {
  const BookPassage({
    required this.text,
    required this.chapter,
    required this.locator,
    this.id,
  });

  final String text;
  final String chapter;
  final String locator;
  final int? id;
}
