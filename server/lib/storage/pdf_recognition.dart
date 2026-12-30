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
      SELECT revision, job_json, prefer_ocr, text_revision FROM pdf_ocr_work
      WHERE book_key=? AND file_sha256=?
    ''', [key, sha]).firstOrNull;
    return {
      'revision': row?['revision'] ?? '',
      if (row?['prefer_ocr'] == 1) 'preferOcr': true,
      if (row != null && row['text_revision'] != '')
        'textRevision': row['text_revision'],
      if (row?['job_json'] != null)
        'job': jsonDecode(row!['job_json'] as String),
    };
  }

  Map<String, dynamic> manifest() => {
        ...state(),
        'protectedPages': _protected().toList()..sort(),
        'pages': [
          for (final row in cloud.db.select(r'''
        SELECT page, revision, partial,
               substr(json_extract(data_json,'$.lines[0].text'),1,8) AS sample
        FROM pdf_ocr_pages
        WHERE book_key=? AND file_sha256=? ORDER BY page
      ''', [key, sha]))
            {
              'page': row['page'],
              'revision': row['revision'],
              if (row['partial'] == 1) 'partial': true,
              if (_emptyPage(row['page'], row['sample'])) 'empty': true,
            }
        ],
      };

  // Whole-page writes normalize whitespace-only results to an empty list.
  // Only legacy rows beginning with blank text need the remaining lines.
  bool _emptyPage(int page, String? sample) =>
      sample == null ||
      (sample.trim().isEmpty && !_hasText(read(page)!['lines'] as List));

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
        raw.containsKey('area') ||
        raw['batch'] is! bool? ||
        raw['preferOcr'] is! bool? ||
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
    return {
      'engine': raw['engine'],
      'scope': raw['scope'],
      'total': total,
      'pages': pages,
      if (raw['batch'] == true) 'batch': true,
      if (raw['preferOcr'] == true) 'preferOcr': true,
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

  Map<String, dynamic> _save(Map<String, dynamic> saved, Map? job,
      {bool? preferOcr, bool changed = false}) {
    final revision = const Uuid().v4();
    final previous = saved['preferOcr'] == true;
    final prefer = preferOcr ?? previous;
    final textRevision =
        changed || previous != prefer ? revision : saved['textRevision'] ?? '';
    cloud.db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_work
        (book_key,file_sha256,revision,job_json,prefer_ocr,text_revision)
      VALUES(?,?,?,?,?,?)
    ''', [
      key,
      sha,
      revision,
      job == null ? null : jsonEncode(job),
      prefer ? 1 : 0,
      textRevision
    ]);
    return {
      'revision': revision,
      if (job != null) 'job': job,
      if (prefer) 'preferOcr': true,
      if (textRevision != '') 'textRevision': textRevision,
    };
  }

  Map<String, dynamic> plan(String revision, Map<String, dynamic>? job) {
    final saved = _check(revision);
    if (job?.containsKey('area') == true) throw const FormatException();
    return _save(saved, job);
  }

  Map<String, dynamic> preference(String revision, bool preferOcr) {
    final saved = _check(revision);
    // A deliberate switch also supersedes a pending automatic first use.
    final job = saved['job'] as Map?;
    job?.remove('preferOcr');
    return _save(saved, job, preferOcr: preferOcr);
  }

  Map<String, dynamic> clear(String revision, int? page) {
    final saved = _check(revision);
    final drafts = _protected(page: page, draftsOnly: true);
    if (drafts.isNotEmpty && cloud.db.select('''
      SELECT page FROM pdf_ocr_pages WHERE book_key=? AND file_sha256=?
      AND (? IS NULL OR page=?)
    ''', [key, sha, page, page]).any((r) => drafts.contains(r['page']))) {
      throw const OcrDraftProtected();
    }
    cloud.db.execute('''
      DELETE FROM pdf_ocr_pages WHERE book_key=? AND file_sha256=?
      AND (? IS NULL OR page=?)
    ''', [key, sha, page, page]);
    final changed = cloud.db.updatedRows != 0;
    if (changed) {
      cloud.db.execute("""
        DELETE FROM pdf_review_pages WHERE book_key=? AND file_sha256=?
        AND (? IS NULL OR page=?) AND source LIKE 'ocr:%' AND dirty=0
        AND status NOT IN ('checking','pending')
      """, [key, sha, page, page]);
    }
    return _save(saved, saved['job'] as Map?, changed: changed);
  }

  String get _id =>
      PdfCorrections.bookId(cloud.getBook(key)?.record.fileMd5 ?? '');

  // Conflicted or historical partial corrections are also live records.
  // Read just the keys, without decoding the contents of every corrected page.
  Iterable<int> _corrections(String id, int? page) sync* {
    final rows = page == null ? cloud.db.select('''
            SELECT item_key FROM reading_data_items
            WHERE kind='corrections' AND is_deleted=0 AND item_key>=? AND item_key<?
          ''', ['$id/', '${id}0']) : cloud.db.select('''
            SELECT item_key FROM reading_data_items
            WHERE kind='corrections' AND is_deleted=0 AND item_key=?
          ''', ['$id/$page']);
    for (final row in rows) {
      final number =
          int.tryParse((row['item_key'] as String).substring(id.length + 1));
      if (number != null && number > 0) yield number;
    }
  }

  bool corrected(int page) => _corrections(_id, page).isNotEmpty;

  Set<int> _protected({int? page, bool draftsOnly = false}) {
    final id = _id;
    final protected = <int>{
      if (!draftsOnly) ..._corrections(id, page),
      for (final row in cloud.db.select('''
        SELECT page FROM pdf_review_pages
        WHERE book_key=? AND file_sha256=? AND (dirty=1 OR status IN ('checking','pending'))
        ${page == null ? '' : 'AND page=?'}
      ''', [key, sha, if (page != null) page])) row['page'] as int,
    };
    // 2.1.5 stored drafts under draft.["pdf-ocr",bookKey,sha,"id/page"].
    // Keep the lookup bounded to the current edition, including unusual keys.
    final empty = jsonEncode(['pdf-ocr', key, sha, '$id/']);
    final prefix = 'draft.${empty.substring(0, empty.length - 2)}';
    final rows = page == null
        ? cloud.db.select('''
            SELECT state_key FROM web_state WHERE state_key>=? AND state_key<?
          ''', [prefix, '$prefix:'])
        : cloud.db.select('SELECT state_key FROM web_state WHERE state_key=?',
            ['$prefix$page"]']);
    for (final row in rows) {
      final name = row['state_key'] as String;
      if (!name.endsWith('"]') || name.length <= prefix.length + 2) continue;
      final number =
          int.tryParse(name.substring(prefix.length, name.length - 2));
      if (number != null && number > 0) protected.add(number);
    }
    return protected;
  }

  Map<String, dynamic> checkPage(String revision, int page, String engine,
      String scope, List<double>? box) {
    final job = _check(revision)['job'] as Map<String, dynamic>?;
    if (box != null ||
        job == null ||
        job['area'] != null ||
        job['engine'] != engine ||
        job['scope'] != scope ||
        !(job['pages'] as List).contains(page)) throw const OcrChanged();
    return job;
  }

  bool skipPage(int page, Map<String, dynamic> job) =>
      _protected(page: page).isNotEmpty ||
      ((job['total'] > 1 || job['batch'] == true) && cloud.db.select('''
        SELECT 1 FROM pdf_ocr_pages
        WHERE book_key=? AND file_sha256=? AND page=? AND partial=0
      ''', [key, sha, page]).isNotEmpty);

  static bool _hasText(List lines) =>
      lines.any((line) => (line['text'] as String).trim().isNotEmpty);

  Map<String, dynamic> finish(String revision, int page,
      List<Map<String, dynamic>> lines, List<double>? area) {
    final saved = _check(revision);
    final job = saved['job'] as Map<String, dynamic>?;
    if (area != null ||
        job == null ||
        job['area'] != null ||
        !(job['pages'] as List).contains(page)) throw const OcrChanged();
    // A second device may have edited the page while OCR was running.
    final skip = skipPage(page, job);
    final remaining = (job['pages'] as List)..remove(page);
    final pending = remaining.isEmpty ? null : job;
    if (skip) return {'work': _save(saved, pending), 'skipped': true};

    final previous = cloud.db.select('''
      SELECT data_json, partial FROM pdf_ocr_pages
      WHERE book_key=? AND file_sha256=? AND page=?
    ''', [key, sha, page]).firstOrNull;
    final old = previous?['data_json'] as String?;
    final hasText = _hasText(lines);
    if (!hasText && old != null && _hasText(jsonDecode(old)['lines'] as List)) {
      return {'work': _save(saved, pending), 'skipped': true, 'kept': true};
    }

    // Consume this request once. Empty, skipped and failed pages leave it
    // pending for the first successful whole page of this job.
    final activate = hasText && job.remove('preferOcr') == true;
    final result = {'lines': hasText ? lines : const <Map<String, dynamic>>[]};
    final data = jsonEncode(result);
    final next = _save(saved, pending,
        preferOcr: activate ? true : null,
        changed: old != data || previous?['partial'] != 0);
    cloud.db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
      VALUES(?,?,?,?,0,?)
    ''', [key, sha, page, next['revision'], data]);
    // A previous decision or clean check belongs to that text only.
    // Pending proposals and human edits were protected by skipPage.
    if (hasText && old == data && previous?['partial'] == 0) {
      cloud.db.execute("""
        UPDATE pdf_review_pages SET source=?
        WHERE book_key=? AND file_sha256=? AND page=? AND source LIKE 'ocr:%'
      """, ["ocr:${next['revision']}", key, sha, page]);
    } else if (hasText) {
      cloud.db.execute("""
        DELETE FROM pdf_review_pages WHERE book_key=? AND file_sha256=? AND page=?
        AND dirty=0 AND status NOT IN ('checking','pending')
        AND (source='native' OR source LIKE 'ocr:%')
      """, [key, sha, page]);
    }
    return {'work': next, ...result};
  }
}

class OcrChanged implements Exception {
  const OcrChanged();
}

class OcrDraftProtected implements Exception {
  const OcrDraftProtected();
}
