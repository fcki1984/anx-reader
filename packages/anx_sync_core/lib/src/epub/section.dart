class Section {
  final String title;
  final String content;
  final int level;

  // A large chapter may occupy multiple spine files but has one TOC entry.
  final bool continuation;
  Section(this.title, this.content, this.level, {this.continuation = false});

  @override
  String toString() {
    final prefix = '#' * level;
    return '$prefix $title\n$content';
  }
}
