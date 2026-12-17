import 'dart:convert';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';

import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:crypto/crypto.dart';

/// A thematic discussion has no single parent book. Keep the identity of
/// each source independent of this device's database IDs.
typedef CitationBook = ({String fingerprint, String title});

/// Offsets in the original passage, scoped to one assistant message. Neither
/// database row IDs nor the actual source text are part of the transcript.
class BookCitation {
  const BookCitation(
      {required this.number,
      this.source,
      required this.locator,
      required this.digest,
      required this.chapter,
      required this.start,
      required this.end});
  final int number;
  final CitationBook? source;
  final String locator;
  final String digest;
  final String chapter;
  final int start;
  final int end;

  // A local note has no stable SQLite id across devices. Its sync key
  // identifies the post, and the digest invalidates edited quotations.
  bool get isNote => locator.startsWith('anx-note:');
  static String _digest(List<String?> parts) =>
      sha256.convert(utf8.encode(jsonEncode(parts))).toString();
  static String noteLocator(BookNote note) =>
      'anx-note:${_digest([note.type, note.cfi])}';
  static String noteDigest(BookNote note) =>
      _digest([note.chapter, note.content, note.readerNote]);
  bool matchesNote(BookNote note) =>
      isNote && locator == noteLocator(note) && digest == noteDigest(note);

  static String hash(BookPassage p) =>
      sha256.convert(utf8.encode(p.text)).toString();

  factory BookCitation.match(int number, BookPassage passage, String phrase,
      {CitationBook? source}) {
    final pattern = phrase.split(' ').map(RegExp.escape).join(r'\s+');
    final match = RegExp(pattern).firstMatch(passage.text);
    if (match == null) throw const FormatException('Unverified citation');
    return BookCitation(
        number: number,
        source: source,
        locator: passage.locator,
        digest: hash(passage),
        chapter: passage.chapter,
        start: match.start,
        end: match.end);
  }

  String? quote(BookPassage p) => locator == p.locator &&
          digest == hash(p) &&
          start >= 0 &&
          end <= p.text.length &&
          start < end
      ? p.text.substring(start, end)
      : null;

  Map<String, dynamic> toJson() => {
        'number': number,
        if (source case final s?)
          'source': {'fingerprint': s.fingerprint, 'title': s.title},
        'locator': locator,
        'digest': digest,
        'chapter': chapter,
        'start': start,
        'end': end
      };

  factory BookCitation.fromJson(Map<String, dynamic> map) {
    CitationBook? source;
    if (map.containsKey('source')) {
      if (map['source'] case {'fingerprint': String f, 'title': String t}
          when RegExp(r'^[a-f0-9]{32}$').hasMatch(f) && t.isNotEmpty) {
        source = (fingerprint: f, title: t);
      } else {
        throw const FormatException('Invalid source book');
      }
    }
    if (map
        case {
          'number': int n,
          'locator': String l,
          'digest': String d,
          'chapter': String c,
          'start': int a,
          'end': int b
        }) {
      if (n >= 1 &&
          n <= 8 &&
          l.isNotEmpty &&
          l.length <= 8192 &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(d) &&
          a >= 0 &&
          a < b) {
        return BookCitation(
            source: source,
            number: n,
            locator: l,
            digest: d,
            chapter: c,
            start: a,
            end: b);
      }
    }
    throw const FormatException('Invalid citation');
  }
}

class BookEvidence {
  const BookEvidence({required this.scope, required this.citations});
  final String scope;
  final List<BookCitation> citations;

  Map<String, dynamic> toJson() =>
      {'scope': scope, 'citations': citations.map((c) => c.toJson()).toList()};

  factory BookEvidence.fromJson(Map<String, dynamic> map) {
    if (map case {'scope': String scope, 'citations': List citations}) {
      if (const {'whole', 'chapter', 'read'}.contains(scope) &&
          citations.isNotEmpty &&
          citations.length <= 8 &&
          citations.every((c) => c is Map<String, dynamic>)) {
        return BookEvidence(scope: scope, citations: [
          for (final c in citations)
            BookCitation.fromJson(c as Map<String, dynamic>)
        ]);
      }
    }
    throw const FormatException('Invalid evidence');
  }
}

/// Per-turn source numbers are assigned here, never by the model. Only
/// locators, verified offsets and hashes are persisted with the assistant.
class ChatBookSources {
  ChatBookSources(this.bookId, {this.skillBook});
  final Book? skillBook;
  final int bookId;
  final _items = <BookCitation>[];

  int? addNote(BookNote note) {
    if (note.bookId != bookId || note.cfi.isEmpty) return null;
    final locator = BookCitation.noteLocator(note);
    for (final item in _items) {
      if (item.locator == locator && item.matchesNote(note)) return item.number;
    }
    // Leave room for passages when notes are requested first.
    if (_items.length >= 8 || _items.where((c) => c.isNote).length >= 4)
      return null;
    final size = note.content.length + (note.readerNote?.length ?? 0);
    if (size == 0) return null;
    final number = _items.length + 1;
    _items.add(BookCitation(
        number: number,
        locator: locator,
        digest: BookCitation.noteDigest(note),
        chapter: note.chapter,
        start: 0,
        end: size));
    return number;
  }

  int? add(int id, BookPassage passage, int start, int end) {
    if (bookId != id ||
        start < 0 ||
        end <= start ||
        end > passage.text.length) {
      return null;
    }
    final hash = BookCitation.hash(passage);
    for (final item in _items) {
      if (item.locator == passage.locator &&
          item.digest == hash &&
          item.start == start &&
          item.end == end) return item.number;
    }
    if (_items.length >= 8) return null;
    final number = _items.length + 1;
    _items.add(BookCitation(
        number: number,
        locator: passage.locator,
        digest: hash,
        chapter: passage.chapter,
        start: start,
        end: end));
    return number;
  }

  BookEvidence? get evidence => _items.isEmpty
      ? null
      : BookEvidence(scope: 'whole', citations: List.unmodifiable(_items));
}
