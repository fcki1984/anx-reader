import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:anx_reader/utils/epub_cfi.dart';

import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:sqlite3/sqlite3.dart';

import 'book_passage.dart';

part 'vector_archive.dart';

/// Rebuildable, local-only index. Open and close on the same worker isolate.
class PassageStore {
  PassageStore(String dbPath) : _db = sqlite3.open(dbPath) {
    try {
      _db.execute('PRAGMA busy_timeout = 10000; PRAGMA foreign_keys = ON;');
      if (_db.userVersion < 3) _write(_initialize);
      _hasFts = _db
          .select(
            "SELECT 1 FROM sqlite_master WHERE name = 'passage_fts'",
          )
          .isNotEmpty;
    } catch (_) {
      close();
      rethrow;
    }
  }

  final Database _db;
  late final bool _hasFts;

  void close() => _db.dispose();

  void _write(void Function() operation) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      operation();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _initialize() {
    // Another isolate may have initialized the database while we waited.
    if (_db.userVersion >= 3) return;
    _db.execute('''
      CREATE TABLE IF NOT EXISTS pdf_sources (
        book_key TEXT PRIMARY KEY, revisions TEXT NOT NULL
      ) WITHOUT ROWID
    ''');
    if (_db.userVersion == 2) {
      _db.userVersion = 3;
      return;
    }
    if (_db.userVersion == 1) {
      // Old EPUB titles alone cannot disambiguate repeated headings.
      // Leave their IDs null until the book is next opened and re-extracted.
      _db.execute('''
        ALTER TABLE passages ADD COLUMN chapter_id TEXT;
        UPDATE passages SET chapter_id = section WHERE locator LIKE 'pdf-%';
      ''');
      _db.userVersion = 3;
      return;
    }
    _db.execute('''
      CREATE TABLE passages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_key TEXT NOT NULL,
        section TEXT NOT NULL,
        chapter_id TEXT,
        chapter TEXT NOT NULL,
        locator TEXT NOT NULL,
        body TEXT NOT NULL
      );
      CREATE INDEX by_book ON passages(book_key, section);
      CREATE TABLE vectors (
        passage_id INTEGER REFERENCES passages(id) ON DELETE CASCADE,
        model TEXT NOT NULL,
        embedding BLOB NOT NULL,
        PRIMARY KEY(passage_id, model)
      ) WITHOUT ROWID;
    ''');
    try {
      _db.execute('''
        CREATE VIRTUAL TABLE passage_fts USING fts5(
          body, content='passages', content_rowid='id', tokenize='trigram'
        )
      ''');
    } on SqliteException catch (error) {
      // Some system SQLite builds omit FTS5 or predate the trigram tokenizer.
      if (!error.message.contains('no such module') &&
          !error.message.contains('no such tokenizer')) {
        rethrow;
      }
    }
    _db.userVersion = 3;
  }

  bool hasBook(String key) => _db.select(
        'SELECT 1 FROM passages WHERE book_key = ? AND chapter_id IS NOT NULL LIMIT 1',
        [key],
      ).isNotEmpty;

  void removeBook(int id) => _write(() => _remove('$id:*'));

  /// Read existing caches without opening any books. Aggregate separately so
  /// text shared between models contributes to the byte count only once.
  Map<int, BookIndexInfo> inventory({int? bookId}) {
    final filter = bookId == null ? '' : 'WHERE book_key GLOB ?';
    final args = [if (bookId != null) '$bookId:*'];
    final result = <int, BookIndexInfo>{};
    for (final row in _db.select('''
      SELECT book_key, count(*) AS total,
        sum(length(cast(body as blob))+length(cast(chapter as blob))+
        length(cast(locator as blob))+coalesce(length(cast(chapter_id as blob)),0)) AS bytes
      FROM passages $filter GROUP BY book_key
    ''', args)) {
      final key = row['book_key'] as String;
      final id = int.tryParse(key.split(':').first);
      if (id == null) continue;
      result[id] = (
        fingerprint: key.substring(key.indexOf(':') + 1),
        total: row['total'] as int,
        bytes: row['bytes'] as int,
        models: <String, int>{}
      );
    }
    for (final row in _db.select('''
      SELECT book_key, model, count(*) AS done, sum(length(embedding)) AS bytes
      FROM passages JOIN vectors ON passage_id = passages.id
      $filter GROUP BY book_key, model
    ''', args)) {
      final key = row['book_key'] as String;
      final id = int.tryParse(key.split(':').first);
      final info = result[id];
      if (id == null || info == null || key != '$id:${info.fingerprint}')
        continue;
      info.models[row['model'] as String] = row['done'] as int;
      result[id] = (
        fingerprint: info.fingerprint,
        total: info.total,
        bytes: info.bytes + (row['bytes'] as int),
        models: info.models
      );
    }
    return result;
  }

  ({int total, int done, int bytes}) stats(String key, String model) {
    final row = _db.select('''
      SELECT count(*) AS total,
        (SELECT count(*) FROM vectors v JOIN passages p ON p.id=v.passage_id
           WHERE p.book_key=? AND v.model=?) AS done,
        coalesce(sum(length(cast(body as blob))+length(cast(chapter as blob))+
          length(cast(locator as blob))+coalesce(length(cast(chapter_id as blob)),0)),0) +
        (SELECT coalesce(sum(length(v.embedding)),0) FROM vectors v
          JOIN passages p ON p.id=v.passage_id WHERE p.book_key=?) AS bytes
        FROM passages WHERE book_key=?
    ''', [key, model, key, key]).single;
    return (
      total: row['total'] as int,
      done: row['done'] as int,
      bytes: row['bytes'] as int
    );
  }

  void _remove(String pattern) {
    if (_hasFts) {
      _db.execute('''
        INSERT INTO passage_fts(passage_fts, rowid, body)
        SELECT 'delete', id, body FROM passages WHERE book_key GLOB ?
      ''', [pattern]);
    }
    _db.execute('DELETE FROM passages WHERE book_key GLOB ?', [pattern]);
    _db.execute('DELETE FROM pdf_sources WHERE book_key GLOB ?', [pattern]);
  }

  void replace(String key, List<BookPassage> passages,
      {Map<int, String>? pdfSources}) {
    _write(() {
      _replace(key, passages);
      if (pdfSources != null) _savePdfSources(key, pdfSources);
    });
  }

  /// null requires fresh extraction. Legacy caches only contain native text.
  Map<int, String>? pdfSources(String key) {
    if (!hasBook(key)) return null;
    final row = _db.select('SELECT revisions FROM pdf_sources WHERE book_key=?',
        [key]).firstOrNull;
    if (row == null) return const {};
    final revisions = jsonDecode(row['revisions'] as String) as Map;
    return {
      for (final e in revisions.entries) int.parse(e.key): e.value as String
    };
  }

  void _savePdfSources(String key, Map<int, String> revisions) {
    _db.execute('INSERT OR REPLACE INTO pdf_sources VALUES (?, ?)', [
      key,
      jsonEncode({for (final e in revisions.entries) e.key.toString(): e.value})
    ]);
  }

  /// Correcting a line normally preserves the page's number of chunks. In
  /// that case keep every other row, FTS entry and embedding in place. If a
  /// page gains or loses chunks, rebuild row order from existing local text
  /// without asking PDFium to extract unaffected pages again.
  bool updatePdf(String key, Set<int> pages, List<BookPassage> changes,
      Map<int, String> sources) {
    _write(() {
      final next = <String, List<BookPassage>>{
        for (final page in pages) '/6/${page * 2}': []
      };
      for (final p in changes) {
        next[_section(p.locator)]!.add(p);
      }
      final replacements = <(Row, BookPassage)>[];
      for (final entry in next.entries) {
        final rows = _db.select(
            'SELECT * FROM passages WHERE book_key=? AND section=? ORDER BY id',
            [key, entry.key]);
        if (rows.length != entry.value.length) {
          final all = _db
              .select(
                  'SELECT * FROM passages WHERE book_key=? ORDER BY id', [key])
              .where((r) => !next.containsKey(r['section']))
              .map(_passage)
              .toList();
          all.addAll(changes);
          all.sort((a, b) {
            final page = PdfLocator.extractPageNumber(a.locator)!
                .compareTo(PdfLocator.extractPageNumber(b.locator)!);
            if (page != 0) return page;
            int order(BookPassage p) {
              final ocr = PdfLocator.decodeOcrAnchor(p.locator);
              if (ocr != null) return (ocr.partial ? 1 << 40 : 0) + ocr.start;
              return PdfLocator.decodeSelectionAnchor(p.locator)!.startOffset;
            }

            return order(a).compareTo(order(b));
          });
          // Keep the old rows in this transaction until the new ordered
          // rows exist. Reuse an embedding only for identical text at the
          // same locator, even when a crop added a chunk to an earlier page.
          final prior = 'previous:$key';
          _db.execute(
              'UPDATE passages SET book_key=? WHERE book_key=?', [prior, key]);
          _replace(key, all);
          _db.execute('''
            INSERT INTO vectors(passage_id, model, embedding)
            SELECT n.id, v.model, v.embedding FROM passages o
            JOIN vectors v ON v.passage_id=o.id
            JOIN passages n ON n.book_key=? AND n.section=o.section
              AND n.locator=o.locator AND n.body=o.body
            WHERE o.book_key=?
          ''', [key, prior]);
          _remove(prior);
          _savePdfSources(key, sources);
          return;
        }
        for (final (i, row) in rows.indexed) {
          final p = entry.value[i];
          if (p.text != row['body'] || p.locator != row['locator']) {
            replacements.add((row, p));
          }
        }
      }
      for (final (old, p) in replacements) {
        final id = old['id'];
        if (_hasFts) {
          _db.execute(
              "INSERT INTO passage_fts(passage_fts,rowid,body) VALUES('delete',?,?)",
              [id, old['body']]);
        }
        _db.execute('DELETE FROM vectors WHERE passage_id=?', [id]);
        _db.execute('UPDATE passages SET locator=?,body=? WHERE id=?',
            [p.locator, p.text, id]);
        if (_hasFts) {
          _db.execute(
              'INSERT INTO passage_fts(rowid,body) VALUES(?,?)', [id, p.text]);
        }
      }
      _savePdfSources(key, sources);
    });
    return hasBook(key);
  }

  void _replace(String key, List<BookPassage> passages) {
    if (_upgradeChapters(key, passages)) return;
    // All fingerprints for this book share the same numeric prefix.
    final id = int.parse(key.split(':').first);
    _remove('$id:*');
    final insert = _db.prepare('''
        INSERT INTO passages(book_key, section, chapter_id, chapter, locator, body)
        VALUES (?, ?, ?, ?, ?, ?)
      ''');
    try {
      for (final p in passages) {
        if (p.text.trim().isEmpty) continue;
        final section = _section(p.locator);
        insert.execute([
          key,
          section,
          p.chapterId ?? section,
          p.chapter,
          p.locator,
          p.text,
        ]);
      }
    } finally {
      insert.dispose();
    }
    if (_hasFts) {
      _db.execute('''
          INSERT INTO passage_fts(rowid, body)
          SELECT id, body FROM passages WHERE book_key = ? ORDER BY id
        ''', [key]);
    }
  }

  // Keep the existing FTS rows and model embeddings when only chapter
  // metadata changed. A different chunk layout requires a normal rebuild.
  bool _upgradeChapters(String key, List<BookPassage> passages) {
    final old = _db.select('''
      SELECT id FROM passages
      WHERE book_key = ? AND chapter_id IS NULL ORDER BY id
    ''', [key]);
    if (old.isEmpty || old.length != passages.length) return false;
    final update = _db.prepare('''
      UPDATE passages SET chapter_id = ?, chapter = ?
      WHERE id = ? AND locator = ? AND body = ?
    ''');
    try {
      for (final (i, p) in passages.indexed) {
        update.execute([
          p.chapterId ?? _section(p.locator),
          p.chapter,
          old[i]['id'],
          p.locator,
          p.text,
        ]);
        if (_db.updatedRows != 1) return false;
      }
      return true;
    } finally {
      update.dispose();
    }
  }

  static BookPassage _passage(Row row) => BookPassage(
        id: row['id'],
        chapter: row['chapter'],
        chapterId: row['chapter_id'],
        locator: row['locator'],
        text: row['body'],
      );

  /// Web search can clip both ends and span native chunk boundaries. Scan
  /// only this edition, retaining at most one excerpt's worth of context.
  /// The returned locator always comes from a real native passage.
  BookPassage? uniqueExcerpt(String key, String excerpt,
      {int? pdfPage, String? focus}) {
    final spaces = RegExp(r'\s+');
    final needle = excerpt
        .replaceAll(spaces, ' ')
        .trim()
        .replaceAll(RegExp(r'^…|…$'), '')
        .trim();
    if (needle.isEmpty || needle.contains('\x00')) return null;
    final target = focus?.replaceAll(spaces, ' ').trim().toLowerCase();
    final offsetInNeedle =
        target == null ? 0 : needle.toLowerCase().indexOf(target);
    if (offsetInNeedle < 0) return null;
    final rows = _db.prepare(pdfPage == null
        ? 'SELECT * FROM passages WHERE book_key=? ORDER BY id'
        : 'SELECT * FROM passages WHERE book_key=? AND section=? ORDER BY id');
    final window = Queue<({int end, BookPassage passage})>();
    String? section;
    var tail = '', offset = 0;
    BookPassage? found;
    try {
      final cursor =
          rows.selectCursor([key, if (pdfPage != null) '/6/${pdfPage * 2}']);
      while (cursor.moveNext()) {
        final row = cursor.current;
        if (section != row['section']) {
          section = row['section'];
          tail = '';
          window.clear();
        }
        final p = _passage(row);
        final previous = window.lastOrNull?.passage;
        final body = p.text.replaceAll(spaces, ' ').trim();
        if (body.isEmpty) continue;
        var gap = '';
        if (previous != null) {
          final joined = _bridge(previous, p);
          if (p.locator.startsWith('pdf-') && joined == null) {
            // A crop and a native passage on the same page are independent.
            tail = '';
            window.clear();
          } else if (joined?.text.length !=
                  previous.text.length + p.text.length ||
              previous.text.trimRight() != previous.text ||
              p.text.trimLeft() != p.text) {
            gap = ' ';
          }
        }
        final text = '$tail$gap$body';
        final start = offset - tail.length;
        offset += gap.length + body.length;
        window.add((end: offset, passage: p));
        final i = text.indexOf(needle);
        if (i >= 0) {
          if (found != null || text.indexOf(needle, i + 1) >= 0) return null;
          final at = start + i + offsetInNeedle;
          final hit = window.firstWhere((r) => r.end > at);
          found = target != null && at + target.length > hit.end
              ? _withNext(key, hit.passage)
              : hit.passage;
          if (found == null) return null;
        }
        tail = text.substring(math.max(0, text.length - needle.length + 1));
        while (window.isNotEmpty && window.first.end <= offset - tail.length) {
          window.removeFirst();
        }
      }
      return found;
    } finally {
      rows.dispose();
    }
  }

  List<BookPassage> recent(String key, String locator, {int limit = 8}) {
    if (limit <= 0) return [];
    final ids = _eligibleIds(key, locator, PassageScope.read);
    if (ids == null || ids.isEmpty) return [];
    final recentIds = ids.toList()..sort();
    return _passagesByIds(key, recentIds.reversed.take(limit).toList());
  }

  BookPassage? resolve(String key, String locator, String digest,
      {PassageScope scope = PassageScope.whole, String? boundary}) {
    Set<int>? eligible;
    if (scope != PassageScope.whole) {
      if (boundary == null || boundary.isEmpty) return null;
      eligible = _eligibleIds(key, boundary, scope);
      if (eligible == null || eligible.isEmpty) return null;
    }
    final row = _db.select('''SELECT * FROM passages
      WHERE book_key = ? AND locator = ? ORDER BY id''', [key, locator]);
    for (final item in row) {
      final passage = _passage(item);
      if ((eligible == null || eligible.contains(passage.id)) &&
          sha256.convert(utf8.encode(passage.text)).toString() == digest)
        return passage;
    }
    // Search-only ranges can span two existing index rows. Verify both
    // endpoints and the exact combined text before restoring such a citation.
    final bounds = _epubRange.firstMatch(locator);
    final pdf = PdfLocator.decodeSelectionAnchor(locator) != null ||
        PdfLocator.decodeOcrAnchor(locator) != null;
    if (row.isEmpty && (bounds != null || pdf)) {
      final candidates = bounds == null
          ? _db.select('SELECT * FROM passages WHERE book_key=? AND section=?',
              [key, _section(locator)])
          : _db.select(
              "SELECT * FROM passages WHERE book_key=? AND section=? AND instr(replace(locator, ',', ''),?)=1",
              [key, _section(locator), 'epubcfi(${bounds[1]}${bounds[2]}/']);
      for (final item in candidates) {
        if (eligible != null && !eligible.contains(item['id'])) continue;
        final hit = _withNext(key, _passage(item), eligible: eligible);
        if (hit != null &&
            hit.locator == locator &&
            sha256.convert(utf8.encode(hit.text)).toString() == digest) {
          return hit;
        }
      }
    }
    return null;
  }

  Set<int>? _eligibleIds(String key, String locator, PassageScope scope) {
    if (scope == PassageScope.chapter) {
      final ids = _chapterIds(key, locator);
      return ids?.toSet();
    }
    final isEpub = _isEpubBook(key);
    final isPdf = !isEpub;
    if (isPdf) {
      final page = PdfLocator.extractPageNumber(locator);
      if (page == null || page < 1) return null;
      final rows = _db
          .select('SELECT id, locator FROM passages WHERE book_key = ?', [key]);
      final passages =
          rows.map((r) => (r['id'] as int, r['locator'] as String)).toList();
      final pages = passages
          .map((p) => PdfLocator.extractPageNumber(p.$2))
          .whereType<int>();
      if (pages.isEmpty || page > pages.reduce(math.max)) return null;
      return {
        for (final (id, value) in passages)
          if (_pdfPassageEndsBefore(value, page)) id,
      };
    }
    final target = EpubCfi.bounds(locator);
    if (target == null || !_hasEpubLocation(key, locator, target.$1))
      return null;
    final rows = _db
        .select('SELECT id, locator FROM passages WHERE book_key = ?', [key]);
    return {
      for (final row in rows)
        if (EpubCfi.bounds(row['locator'] as String) case final bounds?)
          if (EpubCfi.compare(bounds.$2, target.$1) <= 0) row['id'] as int,
    };
  }

  bool _pdfPassageEndsBefore(String locator, int page) {
    final range = PdfLocator.decodeSelectionAnchor(locator);
    if (range != null) {
      return range.endPage < page;
    }
    final passagePage = PdfLocator.extractPageNumber(locator);
    if (passagePage == null) return false;
    return passagePage < page;
  }

  List<BookPassage> _passagesByIds(String key, List<int> ids) {
    if (ids.isEmpty) return [];
    final rows = _db.select('''SELECT * FROM passages WHERE book_key = ?
      AND id IN (${ids.join(',')})''', [key]);
    final byId = {for (final row in rows) row['id'] as int: _passage(row)};
    return ids.map((id) => byId[id]).whereType<BookPassage>().toList();
  }

  bool _hasEpubLocation(String key, String locator, List<int> target) {
    final section = _section(locator);
    final sectionSteps = EpubCfi.parsePath(section);
    final rows = _db.select('''SELECT locator, chapter_id FROM passages
      WHERE book_key = ? AND section = ?''', [key, section]);
    if (rows.isEmpty) return false;
    if (sectionSteps != null && EpubCfi.compare(target, sectionSteps) == 0) {
      return true;
    }
    List<int>? minStart;
    List<int>? maxEnd;
    for (final row in rows) {
      for (final value in [
        row['locator'] as String,
        row['chapter_id'] as String?
      ]) {
        if (value == null) continue;
        final bounds = EpubCfi.bounds(value);
        if (bounds == null) continue;
        if (minStart == null || EpubCfi.compare(bounds.$1, minStart) < 0) {
          minStart = bounds.$1;
        }
        if (maxEnd == null || EpubCfi.compare(bounds.$2, maxEnd) > 0) {
          maxEnd = bounds.$2;
        }
      }
    }
    return minStart != null &&
        maxEnd != null &&
        EpubCfi.compare(target, minStart) >= 0 &&
        EpubCfi.compare(target, maxEnd) <= 0;
  }

  bool _isEpubBook(String key) => _db.select('''
    SELECT 1 FROM passages WHERE book_key = ? AND instr(locator, '!') > 0 LIMIT 1
  ''', [key]).isNotEmpty;

  List<BookPassage> chapter(String key, String locator) {
    final ids = _chapterIds(key, locator);
    return ids == null ? [] : _passagesByIds(key, ids);
  }

  List<int>? _chapterIds(String key, String locator) {
    final section = _section(locator);
    if (!_isEpubBook(key)) {
      final page = PdfLocator.extractPageNumber(locator);
      if (page == null) return null;
      final rows =
          _db.select('SELECT locator FROM passages WHERE book_key = ?', [key]);
      final pages = rows
          .map((r) => PdfLocator.extractPageNumber(r['locator'] as String))
          .whereType<int>();
      if (pages.isEmpty || page > pages.reduce(math.max)) return null;
    } else {
      final target = EpubCfi.bounds(locator);
      if (target == null || !_hasEpubLocation(key, locator, target.$1))
        return null;
    }
    final chapters = _db.select('''
      SELECT chapter_id, max(locator = ?) AS exact
      FROM passages WHERE book_key = ? AND section = ?
      AND chapter_id IS NOT NULL GROUP BY chapter_id ORDER BY min(id)
    ''', [locator, key, section]);
    if (chapters.isEmpty) return null;
    final exact = chapters.where((row) => row['exact'] == 1).firstOrNull;
    var chapterId = (exact ?? chapters.first)['chapter_id'] as String;
    // A live selection can start between indexed ranges or on an empty
    // anchor. Use the actual chapter boundaries in document order.
    final target = exact == null ? EpubCfi.bounds(locator)?.$1 : null;
    if (target != null) {
      for (final row in chapters.skip(1)) {
        final id = row['chapter_id'] as String;
        final boundary = EpubCfi.bounds(id)?.$1;
        if (boundary != null && EpubCfi.compare(boundary, target) > 0) break;
        if (boundary != null) chapterId = id;
      }
    }
    return _db.select('''
      SELECT id FROM passages WHERE book_key = ? AND section = ?
        AND chapter_id = ? ORDER BY id
    ''', [key, section, chapterId]).map((row) => row['id'] as int).toList();
  }

  // PDF progress uses the same legacy /6/<page * 2> step as Foliate.
  static String _section(String locator) {
    final page = PdfLocator.extractPageNumber(locator);
    if (page != null) return '/6/${page * 2}';
    final path = locator.replaceAll(_assertions, '');
    return RegExp(r'^epubcfi\((/\d+/\d+)').firstMatch(path)?[1] ?? locator;
  }

  static final _assertions = RegExp(r'\[(?:\^.|[^\]^])*\]');

  /// A comparison must never fall back to another occurrence of the words.
  BookPassage? selection(String key, String locator, String text) {
    final bounds = EpubCfi.bounds(locator);
    String normalize(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
    final needle = normalize(text);
    if (bounds == null ||
        needle.isEmpty ||
        EpubCfi.compare(bounds.$1, bounds.$2) >= 0) return null;
    for (final p in chapter(key, locator)) {
      final range = EpubCfi.bounds(p.locator);
      if (range != null &&
          EpubCfi.compare(range.$1, bounds.$1) <= 0 &&
          EpubCfi.compare(range.$2, bounds.$2) >= 0 &&
          normalize(p.text).contains(needle)) return p;
    }
    return null;
  }

  List<BookPassage> nearby(String key, String selected, {String? locator}) {
    final needle = selected.trim().toLowerCase();
    if (needle.isEmpty) return [];
    int? center;
    if (locator != null && locator.isNotEmpty) {
      final section = chapter(key, locator);
      final target = _position(locator);
      // A selection spanning chunks may also occur verbatim much earlier.
      // Prefer the last chunk starting at or before the selection.
      for (final p in section) {
        if (target != null) {
          final start = _position(p.locator);
          if (start != null && start.compareTo(target) <= 0) center = p.id;
        } else if (p.text.toLowerCase().contains(needle)) {
          center = p.id;
          break;
        }
      }
    }
    center ??= _db.select('''
      SELECT id FROM passages WHERE book_key = ? AND instr(lower(body), ?) > 0
      ORDER BY id LIMIT 1
    ''', [key, needle]).firstOrNull?['id'];
    if (center == null) return [];
    return _db.select('''
      SELECT * FROM passages WHERE book_key = ? AND id BETWEEN ? AND ?
      ORDER BY id
    ''', [key, center - 1, center + 1]).map(_passage).toList();
  }

  // Compare numeric CFI steps and the start offset, ignoring ID assertions and
  // the end of a range. Zero padding keeps /10 after /2 in lexical order.
  static String? _position(String locator) {
    final pdf = PdfLocator.decodeSelectionAnchor(locator);
    if (pdf != null) return pdf.startOffset.toString().padLeft(10, '0');
    if (!locator.startsWith('epubcfi(') || !locator.contains('!')) return null;
    final path = locator.replaceAll(_assertions, '').split('!').last;
    return RegExp(r'\d+')
        .allMatches(path.split(',').take(2).join())
        .map((m) => m[0]!.padLeft(10, '0'))
        .join('/');
  }

  List<BookPassage> missingVectors(String key, String model, {int limit = 32}) {
    if (limit <= 0) return [];
    return _db.select('''
      SELECT p.* FROM passages p LEFT JOIN vectors v
      ON p.id = v.passage_id AND v.model = ?
      WHERE p.book_key = ? AND v.passage_id IS NULL ORDER BY p.id LIMIT ?
    ''', [model, key, limit]).map(_passage).toList();
  }

  void saveVectors(
    String key,
    String model,
    List<BookPassage> passages,
    List<List<double>> vectors,
  ) {
    if (passages.length != vectors.length) {
      throw ArgumentError('Embedding count does not match passage count');
    }
    _write(() {
      // Never attach a late response to a different book or a rebuilt index.
      final save = _db.prepare('''
        INSERT OR REPLACE INTO vectors(passage_id, model, embedding)
        SELECT id, ?, ? FROM passages WHERE id = ? AND book_key = ? AND locator = ? AND body = ?
      ''');
      try {
        for (var i = 0; i < passages.length; i++) {
          final values = _normalized(vectors[i]);
          if (values == null || values.length != vectors.first.length) {
            throw ArgumentError('Invalid embedding');
          }
          save.execute([
            model,
            values.buffer.asUint8List(),
            passages[i].id,
            key,
            passages[i].locator,
            passages[i].text
          ]);
        }
      } finally {
        save.dispose();
      }
    });
  }

  static Float32List? _normalized(List<double> values) {
    final norm = math.sqrt(values.fold<double>(0, (s, v) => s + v * v));
    if (norm == 0 || !norm.isFinite) return null;
    final result = Float32List(values.length);
    for (var i = 0; i < result.length; i++) {
      result[i] = values[i] / norm;
    }
    return result;
  }

  // Only bridge ranges whose endpoints belong to the same EPUB text node.
  // Keep the stored passages, their CFIs and vector identities untouched.
  static final _epubRange = RegExp(r'^epubcfi\(([^,]+),(/[^,]+),(/[^,]+)\)$');

  static BookPassage? _bridge(BookPassage left, BookPassage right) {
    if (left.chapterId != right.chapterId) return null;
    if (left.locator.startsWith('pdf-')) {
      // A PDF hit may cross a chunk boundary, never a page or text layer.
      final source = PdfLocator.decodeSelectionAnchor(left.locator);
      final ocr = PdfLocator.decodeOcrAnchor(left.locator);
      final String locator;
      if (source != null) {
        final next = PdfLocator.decodeSelectionAnchor(right.locator);
        if (next == null ||
            !source.isSinglePage ||
            !next.isSinglePage ||
            source.endPage != next.startPage ||
            source.endOffset != next.startOffset) {
          return null;
        }
        locator = PdfLocator.encodeSelectionAnchor(
            startPage: source.startPage,
            startOffset: source.startOffset,
            endOffset: next.endOffset);
      } else if (ocr != null) {
        final next = PdfLocator.decodeOcrAnchor(right.locator);
        if (next == null ||
            ocr.page != next.page ||
            ocr.partial != next.partial ||
            ocr.end != next.start) return null;
        locator = PdfLocator.encodeOcrAnchor(ocr.page, ocr.start, next.end,
            partial: ocr.partial);
      } else {
        return null;
      }
      return BookPassage(
          id: left.id,
          chapterId: left.chapterId,
          chapter: left.chapter,
          text: left.text + right.text,
          locator: locator);
    }
    final a = _epubRange.firstMatch(left.locator);
    final b = _epubRange.firstMatch(right.locator);
    if (a == null || b == null) return null;
    final end = '${a[1]}${a[3]}';
    final start = '${b[1]}${b[2]}';
    final cut = end.lastIndexOf(':');
    if (cut < 0 || !start.startsWith(end.substring(0, cut + 1))) return null;
    final first = int.tryParse(end.substring(cut + 1));
    final next = int.tryParse(start.substring(cut + 1));
    if (first == null || next == null || next < first) return null;
    final from = '${a[1]}${a[2]}';
    final to = '${b[1]}${b[3]}';
    // Both parents are ancestors of the shared text node. The shallower
    // one also covers adjacent paragraphs already present in either range.
    final parent = a[1]!.length < b[1]!.length ? a[1]! : b[1]!;
    if (!from.startsWith('$parent/') || !to.startsWith('$parent/')) return null;
    // The extractor trims only boundary whitespace within one text node.
    final gap = next == first ? '' : ' ';
    return BookPassage(
        id: left.id,
        chapterId: left.chapterId,
        chapter: left.chapter,
        text: '${left.text}$gap${right.text}',
        locator:
            'epubcfi($parent,${from.substring(parent.length)},${to.substring(parent.length)})');
  }

  BookPassage? _withNext(String key, BookPassage left, {Set<int>? eligible}) {
    final id = left.id! + 1;
    if (eligible != null && !eligible.contains(id)) return null;
    final rows = _db
        .select('SELECT * FROM passages WHERE book_key=? AND id=?', [key, id]);
    return rows.isEmpty ? null : _bridge(left, _passage(rows.first));
  }

  // Check only pairs whose edge characters both occur in the query.
  // Existing full-text hits continue to use their original passages.
  Set<int> _crossings(String key, String term, List<int> exact) {
    final edge = term.runes.length - 1;
    if (edge < 1) return {};
    final chars = term + term.toUpperCase();
    final known = exact.toSet();
    final joined = <int>{};
    final rows = _db.select('''
      SELECT a.id, a.chapter, a.chapter_id, a.locator, substr(a.body, -?) AS body,
             substr(b.body, 1, ?) AS next_body, b.locator AS next_locator
      FROM passages a JOIN passages b ON b.id=a.id+1
      WHERE a.book_key=? AND b.book_key=a.book_key
        AND a.chapter_id IS b.chapter_id AND a.section=b.section
        AND instr(?, substr(a.body,-1))>0 AND instr(?, substr(b.body,1,1))>0
    ''', [edge, edge, key, chars, chars]);
    for (final row in rows) {
      final left = _passage(row);
      if (known.contains(left.id)) continue;
      final right = BookPassage(
          text: row['next_body'],
          locator: row['next_locator'],
          chapterId: left.chapterId,
          chapter: left.chapter);
      final match = _bridge(left, right);
      if (match == null) continue;
      final offset = match.text.toLowerCase().indexOf(term);
      if (offset >= 0 &&
          offset < left.text.length &&
          offset + term.length > left.text.length) {
        joined.add(left.id!);
      }
    }
    return joined;
  }

  /// A shelf query is literal. In particular, keep punctuation, short words,
  /// and quotes instead of applying the question expansion used in search().
  LiteralMatches literal(String key, String query, {String? question}) {
    final term = query.trim().toLowerCase();
    if (term.isEmpty || term.contains('\x00')) {
      return (ids: <int>[], first: null, joined: <int>{});
    }
    final ids = <int>[];
    if (_hasFts && term.runes.length >= 3) {
      final match = '"${term.replaceAll('"', '""')}"';
      final rows = _db.select('''
        SELECT p.id FROM passage_fts JOIN passages p ON p.id=passage_fts.rowid
        WHERE passage_fts MATCH ? AND p.book_key=?
        AND passage_fts.rowid BETWEEN (SELECT min(id) FROM passages WHERE book_key=?)
          AND (SELECT max(id) FROM passages WHERE book_key=?)
        ORDER BY p.id
      ''', [match, key, key, key]);
      ids.addAll(rows.map((r) => r['id'] as int));
    } else if (term.codeUnits.every((c) => c < 128) ||
        term.toUpperCase() == term) {
      final rows = _db.select('''
        SELECT id FROM passages WHERE book_key=? AND instr(lower(body), ?)>0 ORDER BY id
      ''', [key, term]);
      ids.addAll(rows.map((r) => r['id'] as int));
    } else {
      // SQLite lower() only folds ASCII without ICU.
      final statement = _db
          .prepare('SELECT id,body FROM passages WHERE book_key=? ORDER BY id');
      try {
        final cursor = statement.selectCursor([key]);
        while (cursor.moveNext()) {
          final row = cursor.current;
          if ((row['body'] as String).toLowerCase().contains(term)) {
            ids.add(row['id'] as int);
          }
        }
      } finally {
        statement.dispose();
      }
    }
    final joined = _crossings(key, term, ids);
    if (joined.isNotEmpty) {
      ids
        ..addAll(joined)
        ..sort();
    }
    if (question != null &&
        ids.length > 1 &&
        term.length <= 64 &&
        question.length <= 256 &&
        question.toLowerCase().contains(term)) {
      final topic = question.toLowerCase().replaceAll(term, ' ').trim();
      if (topic.length >= 2 && !topic.contains('\x00')) {
        _prioritizeMentions(key, ids, joined, topic);
      }
    }
    return (
      ids: ids,
      joined: joined,
      first: ids.isEmpty ? null : byIds(key, [ids.first], joined: joined).single
    );
  }

  // The model can ask for a name alone. Among exact matches only, prefer
  // occurrences at or next to an event from the reader's actual question.
  // Read a bounded set of candidates, never every occurrence of a common name.
  void _prioritizeMentions(
      String key, List<int> ids, Set<int> joined, String topic) {
    final hits = search(key, topic, limit: 12);
    if (hits.isEmpty) return;
    final mentioned = ids.toSet();
    final preferred = <int>{};
    for (final hit in hits) {
      final id = hit.id!;
      if (mentioned.contains(id)) {
        preferred.add(id);
      } else if (joined.contains(id - 1)) {
        preferred.add(id - 1);
      } else {
        final nearby = [id - 1, id + 1, if (joined.contains(id - 2)) id - 2]
            .where(mentioned.contains)
            .toList();
        if (nearby.isEmpty || hit.chapterId == null) continue;
        final rows = _db.select('''
          SELECT id FROM passages WHERE book_key=? AND chapter_id=? AND section=?
            AND id IN (${nearby.join(',')}) ORDER BY id
        ''', [key, hit.chapterId, _section(hit.locator)]);
        preferred.addAll(rows.map((r) => r['id'] as int));
      }
    }
    if (preferred.isEmpty) return;
    ids.removeWhere(preferred.contains);
    ids.insertAll(0, preferred);
  }

  List<BookPassage> byIds(String key, List<int> ids,
      {Set<int> joined = const {}}) {
    if (ids.isEmpty) return [];
    final rows = _db.select(
        'SELECT * FROM passages WHERE book_key=? AND id IN (${ids.join(',')}) ORDER BY id',
        [key]);
    if (rows.length != ids.length) throw StateError('Index changed');
    return rows.map((row) {
      final passage = _passage(row);
      if (!joined.contains(passage.id)) return passage;
      return _withNext(key, passage) ?? (throw StateError('Index changed'));
    }).toList();
  }

  /// Context is supplementary. Keep every search hit in its original rank,
  /// never return either half of a joined quote or cross chapter/page IDs.
  List<PassageContext> adjacent(
      String key, List<BookPassage> hits, Set<int> joined) {
    final seen = <int>{};
    for (final hit in hits) {
      if (hit.id case final id?) {
        seen.add(id);
        if (joined.contains(id)) seen.add(id + 1);
      }
    }
    final result = <PassageContext>[];
    for (final (i, hit) in hits.take(2).indexed) {
      final id = hit.id;
      if (id == null || hit.chapterId == null) continue;
      final end = joined.contains(id) ? id + 1 : id;
      final rows = _db.select('''
        SELECT * FROM passages WHERE book_key=? AND section=?
          AND chapter_id=? AND id IN (?, ?) ORDER BY id
      ''', [key, _section(hit.locator), hit.chapterId, id - 1, end + 1]);
      for (final row in rows) {
        final passage = _passage(row);
        if (!seen.add(passage.id!)) continue;
        result.add((passage: passage, result: i + 1, before: passage.id! < id));
        if (result.length == 2) return result;
      }
    }
    return result;
  }

  // Keep the similarity order. byIds returns passages in reading order.
  List<BookPassage> semantic(
      String key, String model, List<double> vector, int limit) {
    final probe = _normalized(vector);
    if (probe == null) throw StateError('Invalid query vector');
    final ids =
        _semantic(key, model, probe).take(limit).map((m) => m.$1).toList();
    final rows = {for (final p in byIds(key, ids)) p.id: p};
    return [for (final id in ids) rows[id]!];
  }

  List<SimilarPassage> related(
      String key, String model, List<double> vector, List<int> exact) {
    final probe = _normalized(vector);
    if (probe == null) throw StateError('Invalid query vector');
    final exclude = exact.toSet();
    final scores = Map.fromEntries(_semantic(key, model, probe)
        .where((m) => !exclude.contains(m.$1))
        .take(3)
        .map((m) => MapEntry(m.$1, m.$2)));
    return [
      for (final p in byIds(key, scores.keys.toList()))
        (passage: p, score: scores[p.id]!)
    ];
  }

  List<BookPassage> search(
    String key,
    String query, {
    int limit = 8,
    List<double>? vector,
    bool preferSemantic = false,
    String? model,
    PassageScope scope = PassageScope.whole,
    String? locator,
  }) {
    final phrase = query.trim().toLowerCase().replaceAll('\x00', '');
    if (limit <= 0 || phrase.isEmpty) return [];
    final terms = _terms(phrase);
    final scores = <int, double>{};
    Set<int>? eligible;
    if (scope != PassageScope.whole) {
      if (locator == null || locator.isEmpty) return [];
      eligible = _eligibleIds(key, locator, scope);
      if (eligible == null || eligible.isEmpty) return [];
    }
    final candidateLimit = eligible == null
        ? limit * 3
        : (_db.select('SELECT count(*) AS n FROM passages WHERE book_key = ?',
            [key]).single['n'] as int);
    // Keep BM25 on a reciprocal rank scale. For a paraphrase, a word
    // found by both FTS and the short-word scan counts only once.
    void addRanks(Iterable<int> ids) {
      var rank = 0;
      for (final id in ids.take(candidateLimit)) {
        if (eligible != null && !eligible.contains(id)) continue;
        final bonus = 1 / (60 + ++rank);
        final previous = scores[id] ?? 0.0;
        scores[id] =
            preferSemantic ? math.max(previous, bonus) : previous + bonus;
      }
    }

    final indexed = terms.where((t) => _hasFts && t.runes.length >= 3).toList();
    if (indexed.isNotEmpty) {
      final match =
          indexed.map((t) => '"${t.replaceAll('"', '""')}"').join(' OR ');
      final hits = _db.select('''
        SELECT p.id FROM passage_fts JOIN passages p ON p.id = passage_fts.rowid
        WHERE passage_fts MATCH ? AND p.book_key = ?
        ORDER BY instr(lower(p.body), ?) > 0 DESC, rank, p.id LIMIT ?
      ''', [match, key, phrase, candidateLimit]);
      addRanks(hits.map((r) => r['id'] as int));
    }
    final short = terms.difference(indexed.toSet());
    // Chinese questions can juxtapose two-character words that occur far
    // apart in the text. Only broaden the scan if trigrams found nothing.
    if (scores.isEmpty && phrase.length >= 5 && _questions.hasMatch(phrase)) {
      for (final part in phrase.split(_questions)) {
        if (short.length >= 24) break;
        for (final word in _han.allMatches(part)) {
          final runes = word[0]!.runes.toList();
          for (var i = 0; i + 2 <= runes.length && short.length < 24; i++) {
            short.add(String.fromCharCodes(runes, i, i + 2));
          }
        }
      }
    }
    if (short.isNotEmpty) {
      final count = short.map((_) => '(instr(lower(body), ?) > 0)').join(' + ');
      final hits = _db.select('''
        SELECT id, $count AS hits FROM passages
        WHERE book_key = ? AND hits > 0
        ORDER BY instr(lower(body), ?) > 0 DESC, hits DESC, id LIMIT ?
      ''', [...short, key, phrase, candidateLimit]);
      addRanks(hits.map((r) => r['id'] as int));
    }
    final semanticRank = <int, int>{};
    if (model != null && vector != null) {
      final probe = _normalized(vector);
      if (probe != null) {
        final neighbors = _semantic(key, model, probe, eligible: eligible);
        if (preferSemantic && neighbors.isNotEmpty) {
          // With no exact phrase, preserve the actual similarity gaps.
          // A lexical match can break a near tie (at most 1/61), without
          // promoting a distant passage above a strong semantic result.
          for (final (id, cosine) in neighbors.take(candidateLimit)) {
            if (semanticRank.length < limit) {
              semanticRank[id] = semanticRank.length;
            }
            scores[id] = cosine + (scores[id] ?? 0);
          }
        } else {
          addRanks(neighbors.map((m) => m.$1));
        }
      }
    }
    final ranked = scores.keys.toList()
      ..sort((a, b) {
        final byScore = scores[b]!.compareTo(scores[a]!);
        return byScore != 0 ? byScore : a.compareTo(b);
      });
    // For a paraphrase with no literal match, reserve one result for the
    // closest passage, even if common words dominate lexical ranking.
    if (semanticRank.isNotEmpty) {
      final closest = semanticRank.keys.first;
      ranked.remove(closest);
      ranked.insert(0, closest);
    }
    final ids = ranked.take(limit).toList();
    if (ids.isEmpty) return [];
    // A definition or qualification can sit between two mentions of the
    // search term. Restore a stronger semantic hit before the second mention
    // only when all three passages belong to the same chapter and section.
    final gaps = <int, int>{};
    if (semanticRank.isNotEmpty) {
      final seen = <int>{};
      for (final (rank, id) in ids.indexed) {
        for (final middle in [id - 1, id + 1]) {
          if (seen.contains(2 * middle - id) &&
              !seen.contains(middle) &&
              (semanticRank[middle] ?? limit) < rank) {
            gaps[id] = middle;
          }
        }
        seen.add(id);
      }
    }
    final candidates = {...ids, ...gaps.values};
    final rows = _db.select('''
      SELECT * FROM passages WHERE book_key = ? AND id IN (${candidates.join(',')})
    ''', [key]);
    final byId = {for (final row in rows) row['id']: _passage(row)};
    final result = <int>{};
    for (final id in ids) {
      final middle = gaps[id];
      if (middle != null && byId[middle]?.chapterId != null) {
        final center = byId[middle]!;
        if ([byId[middle - 1], byId[middle + 1]].every((p) =>
            p != null &&
            p.chapterId == center.chapterId &&
            _section(p.locator) == _section(center.locator))) {
          result.add(middle);
        }
      }
      result.add(id);
    }
    return result.take(limit).map((id) => byId[id]!).toList();
  }

  static final _words = RegExp(
    r'\p{Script=Han}+|(?:(?!\p{Script=Han})[\p{L}\p{N}])+',
    unicode: true,
  );
  static final _han = RegExp(r'\p{Script=Han}+', unicode: true);
  static final _questions = RegExp(
    '为什么|是什么|有什么|怎么样|如何|怎么|什么|哪些|哪里|为何|请问|请解释|书中|作者|提到|的|了|吗|呢|[？?]',
  );
  static final _stopWords = RegExp(
    r'^(who|what|when|where|why|which|how|is|are|was|were|do|does|did|the|of|to|a|an|in|and|or|for|this|that|about|he|she|it|they|we|you)$',
  );

  static Set<String> _terms(String phrase) {
    final terms = <String>{phrase};
    for (final word in _words.allMatches(phrase)) {
      final text = word[0]!;
      if (_stopWords.hasMatch(text)) continue;
      for (final part in text.split(_questions)) {
        if (part.length < 2) continue;
        terms.add(part);
        if (part.length >= 5 && _han.hasMatch(part)) {
          final runes = part.runes.toList();
          for (var i = 0; i + 3 <= runes.length && terms.length < 24; i++) {
            terms.add(String.fromCharCodes(runes, i, i + 3));
          }
        }
        if (terms.length >= 24) return terms;
      }
    }
    return terms;
  }

  List<(int, double)> _semantic(String key, String model, Float32List probe,
      {Set<int>? eligible}) {
    final statement = _db.prepare('''
      SELECT v.passage_id, v.embedding FROM passages p JOIN vectors v
      ON p.id = v.passage_id WHERE p.book_key = ? AND v.model = ?
      AND length(v.embedding) = ?
    ''');
    final matches = <(int, double)>[];
    try {
      final cursor = statement.selectCursor([key, model, probe.lengthInBytes]);
      while (cursor.moveNext()) {
        final row = cursor.current;
        final passageId = row['passage_id'] as int;
        if (eligible != null && !eligible.contains(passageId)) continue;
        final stored = Float32List.sublistView(row['embedding'] as Uint8List);
        var cosine = 0.0;
        for (var i = 0; i < probe.length; i++) {
          cosine += stored[i] * probe[i];
        }
        if (cosine > 0) matches.add((passageId, cosine));
      }
    } finally {
      statement.dispose();
    }
    matches.sort((a, b) => b.$2.compareTo(a.$2));
    return matches;
  }
}
