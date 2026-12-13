import 'dart:convert';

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
