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
        content: text,
      );
    }
    return null;
  }
}

/// Constants and helpers for note/thought `type` encoding shared across
/// Flutter clients, Dart cloud server, and Web APIs.
abstract final class NoteTypeCodec {
  static const String thoughtPrefix = 'thought:v1:';

  static bool isThought(String type) => type.startsWith(thoughtPrefix);

  static bool isAiThought(String type) => type.startsWith('${thoughtPrefix}ai:');

  static String? thoughtId(String type) {
    if (!isThought(type)) return null;
    final parts = type.split(':');
    return parts.length > 3 && parts[3].isNotEmpty ? parts[3] : null;
  }

  static String? replyTo(String type) {
    if (!isThought(type)) return null;
    final parts = type.split(':');
    return parts.length > 4 && parts[4].isNotEmpty ? parts[4] : null;
  }

  static String buildThoughtType({
    required String id,
    bool isAi = false,
    String? replyToId,
  }) {
    final role = isAi ? 'ai' : 'me';
    if (replyToId != null && replyToId.isNotEmpty) {
      return '$thoughtPrefix$role:$id:$replyToId';
    }
    return '$thoughtPrefix$role:$id';
  }
}
