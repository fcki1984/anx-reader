import 'dart:convert';

/// A frozen passage, independent of the original annotation and its discussion.
/// The book key is portable across libraries with different SQLite row IDs.
class NoteReference {
  const NoteReference({
    required this.bookKey,
    required this.bookTitle,
    this.author = '',
    required this.chapter,
    required this.cfi,
    required this.content,
  });

  final String bookKey, bookTitle, author, chapter, cfi, content;
  String get label =>
      [bookTitle, chapter].where((s) => s.isNotEmpty).join(' · ');
  Map<String, dynamic> toJson() => {
        'v': 1,
        'bookKey': bookKey,
        'bookTitle': bookTitle,
        'author': author,
        'chapter': chapter,
        'cfi': cfi,
        'content': content,
      };

  static NoteReference? fromJson(Object? raw) {
    if (raw is String) {
      try {
        raw = jsonDecode(raw);
      } on FormatException {
        return null;
      }
    }
    if (raw
        case {
          'v': 1,
          'bookKey': String key,
          'bookTitle': String title,
          'chapter': String chapter,
          'cfi': String cfi,
          'content': String text,
        }) {
      if (key.isEmpty || cfi.trim().isEmpty || text.trim().isEmpty) return null;
      return NoteReference(
          bookKey: key,
          bookTitle: title,
          chapter: chapter,
          author: raw['author'] is String ? raw['author'] as String : '',
          cfi: cfi,
          content: text);
    }
    return null;
  }
}

class BookNote {
  int? id;
  int bookId;
  String content;
  String cfi;
  String chapter;
  String type;
  String color;
  String? readerNote;
  String? excerptSourcesJson;
  NoteReference? reference;
  String? get referenceJson => reference == null ? null : jsonEncode(reference);
  DateTime? createTime;
  DateTime updateTime;

  // Sync v2 keys notes by book, type and CFI. A versioned type with a
  // per-entry UUID keeps independent posts at the same CFI distinct even
  // when a legacy client relays the snapshot. Never put prose in this key.
  static const thoughtPrefix = 'thought:v1:';
  bool get isThought => type.startsWith(thoughtPrefix);
  bool get isAiThought => type.startsWith('${thoughtPrefix}ai:');
  String? get thoughtId =>
      isThought ? type.split(':').elementAtOrNull(3) : null;
  String? get replyTo => isThought ? type.split(':').elementAtOrNull(4) : null;
  bool get hasThought =>
      (readerNote ?? '').trim().isNotEmpty && type != 'bookmark';

  void setId(int id) {
    this.id = id;
  }

  BookNote({
    this.id,
    required this.bookId,
    required this.content,
    required this.cfi,
    required this.chapter,
    required this.type,
    required this.color,
    this.readerNote,
    this.excerptSourcesJson,
    this.reference,
    this.createTime,
    required this.updateTime,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'book_id': bookId,
      'content': content,
      'cfi': cfi,
      'chapter': chapter,
      'type': type,
      'color': color,
      'reader_note': readerNote,
      if (excerptSourcesJson != null)
        'excerpt_sources_json': excerptSourcesJson,
      if (reference != null) 'reference_json': referenceJson,
      'create_time': createTime?.toIso8601String(),
      'update_time': updateTime.toIso8601String(),
    };
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'note': content,
      'value': cfi,
      'type': type,
      'color': '#$color',
    };
  }

  factory BookNote.fromDb(Map<String, dynamic> map) {
    final createTimeString = map['create_time'] as String?;
    final updateTimeString = map['update_time'] as String?;

    return BookNote(
      id: map['id'] as int?,
      bookId: map['book_id'] as int,
      content: map['content'] as String? ?? '',
      cfi: map['cfi'] as String? ?? '',
      chapter: map['chapter'] as String? ?? '',
      type: map['type'] as String? ?? '',
      color: map['color'] as String? ?? '',
      readerNote: map['reader_note'] as String?,
      excerptSourcesJson: map['excerpt_sources_json'] as String?,
      reference: NoteReference.fromJson(map['reference_json']),
      createTime:
          createTimeString != null ? DateTime.tryParse(createTimeString) : null,
      updateTime: updateTimeString != null
          ? DateTime.parse(updateTimeString)
          : DateTime.now(),
    );
  }
}
