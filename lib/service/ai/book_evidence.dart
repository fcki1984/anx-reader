import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_sync_core/web_citation_limits.dart';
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
      this.snapshot,
      required this.locator,
      required this.digest,
      required this.chapter,
      required this.start,
      required this.end});
  final int number;
  final CitationBook? source;

  /// Saved web excerpts have no verified native index offsets.
  final String? snapshot;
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
  static String noteLocator(BookNote note, [CitationBook? book]) =>
      'anx-note:${_digest([
            if (book != null) ...[book.fingerprint, book.title],
            note.type,
            note.cfi
          ])}';
  static String noteDigest(BookNote note) =>
      _digest([note.chapter, note.content, note.readerNote]);
  bool matchesNote(BookNote note) =>
      isNote &&
      locator == noteLocator(note, source) &&
      digest == noteDigest(note);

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
        if (snapshot != null) 'snapshot': snapshot,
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
      final text = map['snapshot'];
      if (n >= 1 &&
          n <=
              (text == null
                  ? BookEvidence.maxCitations
                  : WebCitationLimits.count) &&
          l.isNotEmpty &&
          l.length <= 8192 &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(d) &&
          a >= 0 &&
          a < b) {
        if (text != null &&
            (text is! String ||
                source == null ||
                text.isEmpty ||
                text.length > WebCitationLimits.excerpt ||
                a != 0 ||
                b != text.length ||
                l != 'anx-web:$d' ||
                d != sha256.convert(utf8.encode(text)).toString())) {
          throw const FormatException('Invalid web citation');
        }
        return BookCitation(
            snapshot: text as String?,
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
  // Native tools keep their existing collection budget. Web tools support
  // more short note pages, but share the same bounded excerpt payload.
  static const maxCitations = 160;
  const BookEvidence({required this.scope, required this.citations});
  final String scope;
  final List<BookCitation> citations;

  Map<String, dynamic> toJson() =>
      {'scope': scope, 'citations': citations.map((c) => c.toJson()).toList()};

  factory BookEvidence.fromJson(Map<String, dynamic> map) {
    if (map case {'scope': String scope, 'citations': List citations}) {
      if (const {'whole', 'chapter', 'read'}.contains(scope) &&
          citations.isNotEmpty &&
          citations.length <= WebCitationLimits.count &&
          citations.whereType<Map>().map((c) => c['number']).toSet().length ==
              citations.length &&
          citations.every((c) => c is Map<String, dynamic>)) {
        var remaining = WebCitationLimits.totalExcerpt;
        final entries = <BookCitation>[];
        for (final c in citations) {
          final item = BookCitation.fromJson(c as Map<String, dynamic>);
          remaining -= item.snapshot?.length ?? 0;
          if (remaining < 0 ||
              (citations.length > maxCitations && item.snapshot == null)) {
            throw const FormatException('Invalid evidence size');
          }
          entries.add(item);
        }
        return BookEvidence(scope: scope, citations: entries);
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
  final int? bookId;
  final _items = <BookCitation>[];

  int? addNote(BookNote note, Book book, CitationBook? source) {
    if (source == null ||
        note.bookId != book.id ||
        book.isDeleted ||
        source.title != book.title ||
        note.cfi.isEmpty) {
      return null;
    }
    final locator = BookCitation.noteLocator(note, source);
    for (final item in _items) {
      if (item.locator == locator && item.matchesNote(note)) return item.number;
    }
    // Reserve room for passages even when notes are requested first.
    if (_items.length >= BookEvidence.maxCitations ||
        _items.where((c) => c.isNote).length >= BookEvidence.maxCitations - 8) {
      return null;
    }
    final size = note.content.length + (note.readerNote?.length ?? 0);
    if (size == 0) return null;
    final number = _items.length + 1;
    _items.add(BookCitation(
        number: number,
        source: source,
        locator: locator,
        digest: BookCitation.noteDigest(note),
        chapter: note.chapter,
        start: 0,
        end: size));
    return number;
  }

  /// A search outside the attached book must identify the exact indexed
  /// edition. Never use a title, a model-provided hash or a stale DB digest.
  int? add(int id, BookPassage passage, int start, int end,
      {String? indexKey, String? title}) {
    CitationBook? source;
    if (bookId != id) {
      final prefix = '$id:';
      if (id <= 0 ||
          indexKey == null ||
          !indexKey.startsWith(prefix) ||
          title == null ||
          title.trim().isEmpty) {
        return null;
      }
      final digest = indexKey.substring(prefix.length);
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(digest)) return null;
      source = (fingerprint: digest, title: title);
    }
    if (start < 0 || end <= start || end > passage.text.length) {
      return null;
    }
    final hash = BookCitation.hash(passage);
    for (final item in _items) {
      if (item.source == source &&
          item.locator == passage.locator &&
          item.digest == hash &&
          item.start == start &&
          item.end == end) {
        return item.number;
      }
    }
    if (_items.length >= BookEvidence.maxCitations) return null;
    final number = _items.length + 1;
    _items.add(BookCitation(
        number: number,
        source: source,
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

/// Check the actual local file. Stale metadata must never attach a note to
/// a different book. fileKey reuses unchanged fingerprints without indexing.
Future<CitationBook?> noteSourceBook(Book book) async {
  if (book.isDeleted || book.title.isEmpty || !BookIndex.supports(book)) {
    return null;
  }
  final stored = book.md5?.trim().toLowerCase();
  final known = stored != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(stored);
  try {
    final actual = (await BookIndex.instance.fileKey(book)).split(':').last;
    if (known && stored != actual) return null;
    return (fingerprint: actual, title: book.title);
  } on FileSystemException {
    return null;
  }
}

/// Note previews must not fall back to the chat's current book on failure.
/// Even a same-title duplicate needs an unambiguous file match.
Future<Book?> resolveNoteSource(CitationBook source) async {
  final candidates =
      await bookDao.searchBooks(source.title, field: BookSearchField.title);
  Book? match;
  for (final book in candidates.where((b) => b.title == source.title)) {
    if (await noteSourceBook(book) != source) continue;
    if (match != null) return null;
    match = book;
  }
  return match;
}
