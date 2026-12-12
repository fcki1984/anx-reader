import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:sqlite3/sqlite3.dart';

import 'book_passage.dart';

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

  List<BookPassage> chapter(String key, String locator) {
    final section = _section(locator);
    final chapters = _db.select('''
      SELECT chapter_id, max(locator = ?) AS exact
      FROM passages WHERE book_key = ? AND section = ?
      AND chapter_id IS NOT NULL GROUP BY chapter_id ORDER BY min(id)
    ''', [locator, key, section]);
    if (chapters.isEmpty) return [];
    final exact = chapters.where((row) => row['exact'] == 1).firstOrNull;
    var chapterId = (exact ?? chapters.first)['chapter_id'] as String;
    // A live selection can start between indexed ranges or on an empty
    // anchor. Use the actual chapter boundaries in document order.
    final target = exact == null ? _position(locator) : null;
    if (target != null) {
      for (final row in chapters.skip(1)) {
        final id = row['chapter_id'] as String;
        final boundary = _position(id);
        if (boundary != null && boundary.compareTo(target) > 0) break;
        if (boundary != null) chapterId = id;
      }
    }
    return _db.select('''
      SELECT * FROM passages WHERE book_key = ? AND section = ?
        AND chapter_id = ? ORDER BY id
    ''', [key, section, chapterId]).map(_passage).toList();
  }

  // PDF progress uses the same legacy /6/<page * 2> step as Foliate.
  static String _section(String locator) {
    final page = PdfLocator.extractPageNumber(locator);
    if (page != null) return '/6/${page * 2}';
    final path = locator.replaceAll(_assertions, '');
    return RegExp(r'^epubcfi\((/\d+/\d+)').firstMatch(path)?[1] ?? locator;
  }

  static final _assertions = RegExp(r'\[(?:\^.|[^\]^])*\]');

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

  List<BookPassage> search(
    String key,
    String query, {
    int limit = 8,
    List<double>? vector,
    String? model,
  }) {
    final phrase = query.trim().toLowerCase().replaceAll('\x00', '');
    if (limit <= 0 || phrase.isEmpty) return [];
    final terms = _terms(phrase);
    final scores = <int, double>{};
    // Reciprocal rank fusion avoids comparing BM25 values with cosine scores.
    void addRanks(Iterable<int> ids) {
      var rank = 0;
      for (final id in ids.take(limit * 3)) {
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
      ''', [match, key, phrase, limit * 3]);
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
      ''', [...short, key, phrase, limit * 3]);
      addRanks(hits.map((r) => r['id'] as int));
    }
    if (model != null && vector != null) {
      final probe = _normalized(vector);
      if (probe != null) addRanks(_semantic(key, model, probe));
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

  Iterable<int> _semantic(String key, String model, Float32List probe) {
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
        final stored = Float32List.sublistView(row['embedding'] as Uint8List);
        var cosine = 0.0;
        for (var i = 0; i < probe.length; i++) {
          cosine += stored[i] * probe[i];
        }
        if (cosine > 0) matches.add((row['passage_id'] as int, cosine));
      }
    } finally {
      statement.dispose();
    }
    matches.sort((a, b) => b.$2.compareTo(a.$2));
    return matches.map((m) => m.$1);
  }
}
