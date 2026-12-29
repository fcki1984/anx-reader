import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import 'pdf_corrections.dart';

/// Server-owned OCR for one original. It is intentionally separate from
/// user corrections and from the preference snapshot loaded at login.
class PdfRecognition {
  PdfRecognition(this.cloud, this.key, this.sha);
  final CloudDatabase cloud;
  final String key, sha;

  static List<Map<String, dynamic>> inventory(CloudDatabase cloud) => cloud.db
      .select('''
        SELECT p.book_key, p.file_sha256, b.title, w.revision, count(*) AS pages,
          sum(length(CAST(p.data_json AS BLOB))) AS bytes
        FROM pdf_ocr_pages p JOIN books b
          ON b.book_key=p.book_key AND b.file_sha256=p.file_sha256
        JOIN pdf_ocr_work w ON w.book_key=p.book_key AND w.file_sha256=p.file_sha256
        WHERE b.format='pdf' AND b.is_deleted=0
        GROUP BY p.book_key, p.file_sha256 ORDER BY b.title
      ''')
      .map((row) => {
            'bookKey': row['book_key'],
            'sha': row['file_sha256'],
            'title': row['title'],
            'pages': row['pages'],
            'bytes': row['bytes'],
            'revision': row['revision'],
          })
      .toList();

  bool get current {
    final book = cloud.getBook(key);
    return book != null &&
        !book.record.isDeleted &&
        book.format == 'pdf' &&
        book.fileSha256 == sha &&
        sha.isNotEmpty;
  }

  Map<String, dynamic> state() {
    final row = cloud.db.select('''
      SELECT revision, job_json FROM pdf_ocr_work
      WHERE book_key=? AND file_sha256=?
    ''', [key, sha]).firstOrNull;
    return {
      'revision': row?['revision'] ?? '',
      if (row?['job_json'] != null)
        'job': jsonDecode(row!['job_json'] as String),
    };
  }

  Map<String, dynamic> manifest() => {
        ...state(),
        'pages': [
          for (final row in cloud.db.select('''
        SELECT page, revision, partial FROM pdf_ocr_pages
        WHERE book_key=? AND file_sha256=? ORDER BY page
      ''', [key, sha]))
            {
              'page': row['page'],
              'revision': row['revision'],
              if (row['partial'] == 1) 'partial': true,
            }
        ],
      };

  Map<String, dynamic>? read(int page, {String? revision}) {
    final row = cloud.db.select('''
      SELECT revision, data_json FROM pdf_ocr_pages
      WHERE book_key=? AND file_sha256=? AND page=?
    ''', [key, sha, page]).firstOrNull;
    if (row == null || revision != null && row['revision'] != revision)
      return null;
    return jsonDecode(row['data_json'] as String) as Map<String, dynamic>;
  }

  static Map<String, dynamic> validateJob(Object? raw) {
    if (raw is! Map ||
        !const ['rapid', 'vision', 'mineru'].contains(raw['engine']) ||
        raw['scope'] is! String ||
        (raw['scope'] as String).isEmpty ||
        (raw['scope'] as String).length > 4096 ||
        raw['total'] is! int ||
        raw['pages'] is! List) {
      throw const FormatException();
    }
    final pages = raw['pages'] as List;
    final total = raw['total'] as int;
    if (pages.isEmpty || pages.length > total || total > 999999) {
      throw const FormatException();
    }
    var previous = 0;
    for (final p in pages) {
      if (p is! int || p <= previous || p > 999999)
        throw const FormatException();
      previous = p;
    }
    final area = raw['area'];
    if (area != null) {
      if (area is! Map ||
          total != 1 ||
          area['pageNumber'] != pages.single ||
          area.length != 5 ||
          !['left', 'top', 'right', 'bottom'].every((side) =>
              area[side] is num &&
              area[side].isFinite &&
              area[side] >= 0 &&
              area[side] <= 1) ||
          area['left'] >= area['right'] ||
          area['top'] >= area['bottom']) {
        throw const FormatException();
      }
    }
    return {
      'engine': raw['engine'],
      'scope': raw['scope'],
      'total': total,
      'pages': pages,
      if (area != null) 'area': area,
      if (raw['failed'] == true) 'failed': true,
    };
  }

  // All mutations below run in the caller's serialized transaction. Reject
  // stale tabs, including a retry after the previous response was lost.
  Map<String, dynamic> _check(String revision) {
    final saved = state();
    if (!current || saved['revision'] != revision) throw const OcrChanged();
    return saved;
  }

  Map<String, dynamic> _save(Map? job) {
    final revision = const Uuid().v4();
    cloud.db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_work(book_key,file_sha256,revision,job_json)
      VALUES(?,?,?,?)
    ''', [key, sha, revision, job == null ? null : jsonEncode(job)]);
    return {'revision': revision, if (job != null) 'job': job};
  }

  Map<String, dynamic> plan(String revision, Map<String, dynamic>? job) {
    _check(revision);
    return _save(job);
  }

  Map<String, dynamic> clear(String revision, int? page) {
    final saved = _check(revision);
    cloud.db.execute('''
      DELETE FROM pdf_ocr_pages WHERE book_key=? AND file_sha256=?
      AND (? IS NULL OR page=?)
    ''', [key, sha, page, page]);
    return _save(saved['job'] as Map?);
  }

  bool corrected(int page) {
    final md5 = cloud.getBook(key)?.record.fileMd5;
    if (md5 == null || md5.isEmpty) return false;
    return cloud.db.select('''
      SELECT 1 FROM reading_data_items
      WHERE kind='corrections' AND item_key=? AND is_deleted=0
    ''', ['${PdfCorrections.bookId(md5)}/$page']).isNotEmpty;
  }

  Map<String, dynamic> checkPage(String revision, int page, String engine,
      String scope, List<double>? box) {
    final job = _check(revision)['job'] as Map<String, dynamic>?;
    if (job == null ||
        job['engine'] != engine ||
        job['scope'] != scope ||
        !(job['pages'] as List).contains(page)) throw const OcrChanged();
    final area = job['area'] as Map?;
    if (area == null
        ? box != null
        : box == null ||
            area['left'] != box[0] ||
            area['top'] != box[1] ||
            area['right'] != box[2] ||
            area['bottom'] != box[3]) {
      throw const OcrChanged();
    }
    return job;
  }

  bool skipPage(int page, Map<String, dynamic> job) =>
      corrected(page) || (job['total'] > 1 && cloud.db.select('''
        SELECT 1 FROM pdf_ocr_pages
        WHERE book_key=? AND file_sha256=? AND page=? AND partial=0
      ''', [key, sha, page]).isNotEmpty);

  Map<String, dynamic> finish(String revision, int page,
      List<Map<String, dynamic>> lines, List<double>? area) {
    final job = _check(revision)['job'] as Map<String, dynamic>?;
    if (job == null || !(job['pages'] as List).contains(page))
      throw const OcrChanged();
    final skip = skipPage(page, job);
    if (!skip && area != null && lines.isEmpty) throw const EmptyOcrCrop();
    final remaining = (job['pages'] as List)..remove(page);
    final next = _save(remaining.isEmpty ? null : job);
    if (skip) return {'work': next, 'skipped': true};
    final result =
        area == null ? {'lines': lines} : merge(read(page), area, lines);
    cloud.db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
      VALUES(?,?,?,?,?,?)
    ''', [
      key,
      sha,
      page,
      next['revision'],
      result['partial'] == true ? 1 : 0,
      jsonEncode(result)
    ]);
    return {'work': next, ...result};
  }

  static Map<String, dynamic> merge(
      Map? previous, List<double> area, List<Map<String, dynamic>> lines) {
    final merged = <Map>[
      for (final line in previous?['lines'] as List? ?? const [])
        if (_outside(line['box'] as List, area)) line as Map,
      ...lines,
    ];
    merged.sort((a, b) {
      final order = (a['box'][1] as num).compareTo(b['box'][1] as num);
      return order != 0
          ? order
          : (a['box'][0] as num).compareTo(b['box'][0] as num);
    });
    return {
      'lines': merged,
      if (previous == null || previous['partial'] == true) 'partial': true
    };
  }

  static bool _outside(List box, List<double> area) {
    final x = (box[0] + box[2]) / 2, y = (box[1] + box[3]) / 2;
    return box[0] == box[2] ||
        box[1] == box[3] ||
        x < area[0] ||
        x > area[2] ||
        y < area[1] ||
        y > area[3];
  }
}

class OcrChanged implements Exception {
  const OcrChanged();
}

class EmptyOcrCrop implements Exception {
  const EmptyOcrCrop();
}
