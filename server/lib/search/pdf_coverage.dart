import 'dart:convert';

import '../db/cloud_database.dart';
import '../storage/pdf_review.dart';

/// Review decisions change independently of the indexed text. Intersect them
/// with the current edition without expanding long runs into individual pages.
class PdfCoverage {
  const PdfCoverage(this.db);
  final CloudDatabase db;

  static const _reviewed = '''
    EXISTS (SELECT 1 FROM pdf_review_pages r WHERE r.book_key=s.book_key
        AND r.file_sha256=s.file_sha256)
  ''';

  Iterable<Map<String, dynamic>> books(
      {String? book, bool reviewedOnly = false}) sync* {
    final rows = db.db.select('''
      SELECT b.book_key,b.title,s.file_sha256,g.total_pages,g.gap_pages,
        g.ranges_json,$_reviewed AS reviewed
      FROM fts_pdf_coverage g JOIN fts_current s ON s.book_key=g.book_key
        JOIN books b ON b.book_key=s.book_key
      WHERE 1=1 ${book != null ? 'AND s.book_key=?' : ''}
        ${reviewedOnly ? 'AND $_reviewed' : ''}
      ORDER BY g.book_key
    ''', [if (book != null) book]);
    for (final row in rows) {
      final key = row['book_key'] as String, sha = row['file_sha256'] as String;
      final confirmed = row['reviewed'] == 1
          ? (PdfReview.confirmedPages(db, key, sha).toList()..sort())
          : const <int>[];
      final ranges = <List<Object>>[];
      var i = 0, pages = 0;
      for (final range in jsonDecode(row['ranges_json'] as String) as List) {
        var first = range[0] as int;
        final last = range[1] as int, reason = range[2] as String;
        void add(int end) {
          if (end < first) return;
          ranges.add([first, end, reason]);
          pages += end - first + 1;
        }

        while (i < confirmed.length && confirmed[i] <= last) {
          final page = confirmed[i++];
          if (page < first) continue;
          add(page - 1);
          first = page + 1;
        }
        add(last);
      }
      if (reviewedOnly || pages > 0) {
        yield {
          'bookKey': key,
          'title': row['title'],
          'fileSha256': sha,
          'totalPages': row['total_pages'],
          'gapPages': pages,
          'ranges': ranges,
          if (reviewedOnly) 'removed': row['gap_pages'] - pages,
        };
      }
    }
  }

  ({int books, int pages}) reviewed(String? book) {
    if (db.db.select('SELECT 1 FROM pdf_review_pages LIMIT 1').isEmpty) {
      return (books: 0, pages: 0);
    }
    var count = 0, pages = 0;
    for (final row in books(book: book, reviewedOnly: true)) {
      if (row['gapPages'] == 0) count++;
      pages += row['removed'] as int;
    }
    return (books: count, pages: pages);
  }
}
