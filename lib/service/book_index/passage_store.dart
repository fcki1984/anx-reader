import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:sqlite3/sqlite3.dart';

import 'book_passage.dart';
import 'recall.dart';

part 'vector_archive.dart';

/// Rebuildable, local-only index. Open and close on the same worker isolate.
class PassageStore {
  PassageStore(String dbPath) : _db = sqlite3.open(dbPath) {
    try {
      _db.execute('PRAGMA busy_timeout = 10000; PRAGMA foreign_keys = ON;');
      if (_db.userVersion < 2) _write(_initialize);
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
    if (_db.userVersion >= 2) return;
    if (_db.userVersion == 1) {
      // Old EPUB titles alone cannot disambiguate repeated headings.
      // Leave their IDs null until the book is next opened and re-extracted.
      _db.execute('''
        ALTER TABLE passages ADD COLUMN chapter_id TEXT;
        UPDATE passages SET chapter_id = section WHERE locator LIKE 'pdf-%';
      ''');
      _db.userVersion = 2;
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
    _db.userVersion = 2;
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
  }

  void replace(String key, List<BookPassage> passages) {
    _write(() {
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
    });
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

  /// Bounded samples of chapter openings, biased toward introductions. Avoid
  /// reading the whole body into the UI isolate just to show a reading plan.
  List<BookPassage> openings(String key) {
    final rows = _db.select('''
      SELECT min(id) AS first_id, chapter_id, chapter
      FROM passages WHERE book_key = ?
      GROUP BY chapter_id ORDER BY first_id
    ''', [key]);
    if (rows.isEmpty) return [];
    final skip = RegExp(
        r'copyright|版权|版權|封面|^cover$|^目录$|^目錄$|^contents$|^内文$|^內文$',
        caseSensitive: false);
    final intro = RegExp(
        r'序言|前言|导读|導讀|绪论|緒論|^[译譯原自]?\s*序$|preface|introduction',
        caseSensitive: false);
    final chapters = rows
        .where((r) => !skip.hasMatch((r['chapter'] as String).trim()))
        .toList();
    if (chapters.isEmpty) chapters.addAll(rows);
    final chosen = <int>{
      0,
      for (final (i, row) in chapters.indexed)
        if (intro.hasMatch(row['chapter'] as String)) i,
      if (chapters.length > 1) 1,
      for (int i = 1; i < 6; i++) i * chapters.length ~/ 6,
      for (int i = 0; i < math.min(chapters.length, 6); i++) i,
    }.take(6).toList()
      ..sort();
    final ids = <int>[];
    for (final i in chosen) {
      final chapter = chapters[i];
      final start = chapter['first_id'] as int;
      final samples = _db.select('''
        SELECT id, length(body) AS size FROM passages
        WHERE id >= ? AND book_key = ? AND chapter_id = ?
        ORDER BY id LIMIT 3
      ''', [start, key, chapter['chapter_id']]);
      if (samples.isEmpty) continue;
      ids.add((samples.where((s) => (s['size'] as int) >= 48).firstOrNull ??
          samples.first)['id'] as int);
    }
    return _passagesByIds(key, ids);
  }

  /// Material for the reading guide never expands a failed reading boundary.
  /// Only note anchors are inspected. Private comments do not enter the index.
  GuideContext guideContext(String key, String locator, PassageScope scope,
      List<GuideAnchor> anchors) {
    if (scope == PassageScope.whole) {
      return (passages: openings(key), marked: <int, BookPassage>{});
    }
    final eligible = _eligibleIds(key, locator, scope);
    if (eligible == null || eligible.isEmpty) {
      return (passages: <BookPassage>[], marked: <int, BookPassage>{});
    }
    final ordered = eligible.toList()..sort();
    final List<BookPassage> passages;
    if (scope == PassageScope.read) {
      passages = _passagesByIds(key, ordered.reversed.take(4).toList())
          .reversed
          .toList();
    } else {
      final chapter = _passagesByIds(key, ordered);
      final pos = _epubBounds(locator)?.$1;
      final start = pos == null
          ? 0
          : chapter.lastIndexWhere((p) {
              final bounds = _epubBounds(p.locator);
              return bounds != null && _comparePosition(bounds.$1, pos) <= 0;
            });
      passages = chapter.skip(math.max(start, 0)).take(4).toList();
    }
    final marked = <int, BookPassage>{};
    for (final anchor in anchors) {
      final p = selection(key, anchor.locator, anchor.text);
      if (p != null && eligible.contains(p.id)) marked[anchor.id] = p;
      if (marked.length == 4) break;
    }
    return (passages: passages, marked: marked);
  }

  /// Invalid anchors and a valid start of book are different empty states.
  RecallResult? recall(String key, String locator, RecallQuery query) {
    final eligible = _eligibleIds(key, locator, PassageScope.read);
    if (eligible == null) return null;
    final statement =
        _db.prepare('SELECT * FROM passages WHERE book_key = ? ORDER BY id');
    try {
      final rows = statement.selectCursor([key]);
      Iterable<BookPassage> passages() sync* {
        while (rows.moveNext()) {
          final row = rows.current;
          if (eligible.contains(row['id'])) yield _passage(row);
        }
      }

      return query.sample(passages());
    } finally {
      statement.dispose();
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
    final target = _epubBounds(locator);
    if (target == null || !_hasEpubLocation(key, locator, target.$1))
      return null;
    final rows = _db
        .select('SELECT id, locator FROM passages WHERE book_key = ?', [key]);
    return {
      for (final row in rows)
        if (_epubBounds(row['locator'] as String) case final bounds?)
          if (_comparePosition(bounds.$2, target.$1) <= 0) row['id'] as int,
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
    final sectionSteps = _parseCfiPath(section);
    final rows = _db.select('''SELECT locator, chapter_id FROM passages
      WHERE book_key = ? AND section = ?''', [key, section]);
    if (rows.isEmpty) return false;
    if (sectionSteps != null && _comparePosition(target, sectionSteps) == 0) {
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
        final bounds = _epubBounds(value);
        if (bounds == null) continue;
        if (minStart == null || _comparePosition(bounds.$1, minStart) < 0) {
          minStart = bounds.$1;
        }
        if (maxEnd == null || _comparePosition(bounds.$2, maxEnd) > 0) {
          maxEnd = bounds.$2;
        }
      }
    }
    return minStart != null &&
        maxEnd != null &&
        _comparePosition(target, minStart) >= 0 &&
        _comparePosition(target, maxEnd) <= 0;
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
      final target = _epubBounds(locator);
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
    final target = exact == null ? _epubBounds(locator)?.$1 : null;
    if (target != null) {
      for (final row in chapters.skip(1)) {
        final id = row['chapter_id'] as String;
        final boundary = _epubBounds(id)?.$1;
        if (boundary != null && _comparePosition(boundary, target) > 0) break;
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
    final bounds = _epubBounds(locator);
    String normalize(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
    final needle = normalize(text);
    if (bounds == null ||
        needle.isEmpty ||
        _comparePosition(bounds.$1, bounds.$2) >= 0) return null;
    for (final p in chapter(key, locator)) {
      final range = _epubBounds(p.locator);
      if (range != null &&
          _comparePosition(range.$1, bounds.$1) <= 0 &&
          _comparePosition(range.$2, bounds.$2) >= 0 &&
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

  static (List<int>, List<int>)? _epubBounds(String locator) {
    if (!locator.startsWith('epubcfi(') || !locator.endsWith(')')) return null;
    final value = _stripCfiAssertions(locator.substring(8, locator.length - 1));
    final separator = value.lastIndexOf('!');
    if (separator < 0) {
      final steps = _parseCfiPath(value);
      return steps == null ? null : (steps, steps);
    }
    if (separator == 0 || separator == value.length - 1) return null;
    final package = value.substring(0, separator);
    final content = value.substring(separator + 1);
    final packageSteps = _parseCfiPath(package);
    if (packageSteps == null) return null;
    final comma = content.split(',');
    if (comma.length == 1) {
      final steps = _parseCfiPath(content);
      if (steps == null) return null;
      final position = <int>[...packageSteps, ...steps];
      return (position, position);
    }
    if (comma.length != 3) return null;
    final parent = _parseCfiPath(comma[0]);
    final start = _parseCfiPath(comma[1]);
    final end = _parseCfiPath(comma[2]);
    if (parent == null || start == null || end == null) return null;
    final prefix = <int>[...packageSteps, ...parent];
    return (<int>[...prefix, ...start], <int>[...prefix, ...end]);
  }

  static String _stripCfiAssertions(String value) {
    final result = StringBuffer();
    var assertion = false;
    var escaped = false;
    for (final char in value.split('')) {
      if (assertion) {
        if (escaped) {
          escaped = false;
        } else if (char == '^') {
          escaped = true;
        } else if (char == ']') {
          assertion = false;
        }
      } else if (char == '[') {
        assertion = true;
      } else {
        result.write(char);
      }
    }
    if (assertion || escaped) return '';
    return result.toString();
  }

  static List<int>? _parseCfiPath(String path) {
    if (path.isEmpty) return null;
    final result = <int>[];
    var offset = 0;
    final pattern = RegExp(r'/([0-9]+)(?::([0-9]+))?');
    while (offset < path.length) {
      final match = pattern.matchAsPrefix(path, offset);
      if (match == null) return null;
      final stepValue = int.parse(match[1]!);
      result.add(stepValue);
      if (match[2] != null) {
        if (stepValue.isEven) return null;
        if (offset + match[0]!.length != path.length) return null;
        result.add(int.parse(match[2]!));
      }
      offset += match[0]!.length;
    }
    return result.isEmpty ? null : result;
  }

  static int _comparePosition(List<int> a, List<int> b) {
    for (var i = 0; i < math.min(a.length, b.length); i++) {
      final c = a[i].compareTo(b[i]);
      if (c != 0) return c;
    }
    return a.length.compareTo(b.length);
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
        SELECT id, ?, ? FROM passages WHERE id = ? AND book_key = ?
      ''');
      try {
        for (var i = 0; i < passages.length; i++) {
          final values = _normalized(vectors[i]);
          if (values == null || values.length != vectors.first.length) {
            throw ArgumentError('Invalid embedding');
          }
          save.execute(
              [model, values.buffer.asUint8List(), passages[i].id, key]);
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

  /// A shelf query is literal. In particular, keep punctuation, short words,
  /// and quotes instead of applying the question expansion used in search().
  LiteralMatches literal(String key, String query) {
    final term = query.trim().toLowerCase();
    if (term.isEmpty || term.contains('\x00')) {
      return (ids: <int>[], first: null);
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
    return (
      ids: ids,
      first: ids.isEmpty ? null : byIds(key, [ids.first]).single
    );
  }

  List<BookPassage> byIds(String key, List<int> ids) {
    if (ids.isEmpty) return [];
    final rows = _db.select(
        'SELECT * FROM passages WHERE book_key=? AND id IN (${ids.join(',')}) ORDER BY id',
        [key]);
    if (rows.length != ids.length) throw StateError('Index changed');
    return rows.map(_passage).toList();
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
    // Reciprocal rank fusion avoids comparing BM25 values with cosine scores.
    void addRanks(Iterable<int> ids) {
      var rank = 0;
      for (final id in ids.take(candidateLimit)) {
        if (eligible != null && !eligible.contains(id)) continue;
        scores[id] = (scores[id] ?? 0) + 1 / (60 + ++rank);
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
    if (model != null && vector != null) {
      final probe = _normalized(vector);
      if (probe != null) {
        addRanks(
            _semantic(key, model, probe, eligible: eligible).map((m) => m.$1));
      }
    }
    final ranked = scores.keys.toList()
      ..sort((a, b) {
        final byScore = scores[b]!.compareTo(scores[a]!);
        return byScore != 0 ? byScore : a.compareTo(b);
      });
    final ids = ranked.take(limit).toList();
    if (ids.isEmpty) return [];
    final rows = _db.select('''
      SELECT * FROM passages WHERE book_key = ? AND id IN (${ids.join(',')})
    ''', [key]);
    final byId = {for (final row in rows) row['id']: _passage(row)};
    return ids.map((id) => byId[id]).whereType<BookPassage>().toList();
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
