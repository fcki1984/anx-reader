import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../db/cloud_database.dart';

/// One cache per open library, including handlers sharing a SQLite connection.
/// No book path, attachment, source text or translation leaves this report.
class CloudReadingCache {
  factory CloudReadingCache(CloudDatabase db) =>
      _instances[db] ??= CloudReadingCache._(db);
  static final _instances = Expando<CloudReadingCache>();
  CloudReadingCache._(this.db);
  final CloudDatabase db;
  static const _setting = 'translation_cache_limit';
  // Upgrading an unbounded cache should not silently discard existing rows.
  late int _limit = int.tryParse(db.getMeta(_setting)) ?? max(20000, _count);
  int get limit => _limit;
  int get _count =>
      db.db.select('SELECT COUNT(*) FROM translation_cache').single.values.first
          as int;
  static String prefix(String key) => '${sha256.convert(utf8.encode(key))}.';

  // Only live requests need invalidation state. Clearing one book must not
  // drop another book's in-flight results or grow an unbounded revision map.
  final _pending = <Object, String>{};
  Object? begin(String key) {
    if (limit == 0) return null;
    final token = Object();
    _pending[token] = key;
    return token;
  }

  bool current(Object? token) => _pending.containsKey(token);
  void finish(Object? token) => _pending.remove(token);

  Future<void> clear(String? book) => db.writeTxn(() {
        if (book == null) {
          db.db.execute('DELETE FROM translation_cache');
        } else {
          db.db.execute('DELETE FROM translation_cache WHERE cache_key GLOB ?',
              ['${prefix(book)}*']);
        }
        _pending.removeWhere((_, key) => book == null || key == book);
      });

  Future<bool> setLimit(int previous, int next) => db.writeTxn(() {
        if (limit != previous) return false;
        db.setMeta(_setting, '$next');
        trim(next);
        if (next == 0) _pending.clear();
        _limit = next;
        return true;
      });

  void trim(int maximum) {
    final extra = _count - maximum;
    if (extra <= 0) return;
    db.db.execute('''DELETE FROM translation_cache WHERE rowid IN
        (SELECT rowid FROM translation_cache ORDER BY created_at_ms, rowid LIMIT ?)''',
        [extra]);
  }

  // The existing indexed stamp is private to this disposable cache. Refresh
  // it on reuse, including cached-only reads. A row deleted meanwhile stays gone.
  int stamp() {
    final last = db.db
        .select('SELECT MAX(created_at_ms) FROM translation_cache')
        .single
        .values
        .first as int?;
    return max(DateTime.now().millisecondsSinceEpoch, (last ?? 0) + 1);
  }

  Future<void> touch(List<String> keys) => db.writeTxn(() {
        final marks = List.filled(keys.length, '?').join(',');
        db.db.execute(
            'UPDATE translation_cache SET created_at_ms=? WHERE cache_key IN ($marks)',
            [stamp(), ...keys]);
      });

  Map<String, dynamic> usage() {
    final files = <String, Map<String, int>>{};
    for (final row in db.db.select('''SELECT CASE WHEN kind IN
        ('book','cover','source','font','bgimg','vector') THEN kind ELSE 'other' END AS category,
        COUNT(*) AS n, SUM(size_bytes) AS bytes FROM blobs GROUP BY category''')) {
      files[row['category'] as String] = {
        'count': row['n'] as int,
        'bytes': row['bytes'] as int
      };
    }
    var databaseBytes = 0;
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      final path = '${db.dbPath}$suffix';
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) continue;
      final stat = FileStat.statSync(path);
      if (stat.type == FileSystemEntityType.file) databaseBytes += stat.size;
    }
    // Count the stored base64 text, not decoded pixels or JSON overhead.
    // Avoid returning conversations or materializing attachments in Dart.
    final images = db.db.select(r'''
      SELECT COUNT(*) AS n, COALESCE(SUM(length(CAST(data AS BLOB))),0) AS bytes
        FROM (
          SELECT CASE
            WHEN j.type='object' AND (j.fullkey LIKE '$.messages[%].content.parts[%]'
              OR j.fullkey LIKE '$.messages[%].content')
              AND json_extract(j.value,'$.type')='image'
              AND json_type(j.value,'$.data')='text'
            THEN json_extract(j.value,'$.data')
            WHEN j.type='text' AND j.fullkey LIKE '$.messages[%].upload' THEN j.atom
          END AS data
          FROM ai_sessions s, json_tree(CASE
            WHEN (instr(s.payload_json,'"image"') OR instr(s.payload_json,'"upload"'))
              AND json_valid(s.payload_json) THEN s.payload_json ELSE '{}' END, '$.messages') j
        )
        WHERE data IS NOT NULL AND data!=''
    ''').single;
    final rows =
        db.db.select('''SELECT substr(cache_key,1,65) AS prefix, COUNT(*) AS n,
      SUM(length(CAST(source_text AS BLOB))+length(CAST(translated_text AS BLOB))) AS bytes
      FROM translation_cache GROUP BY prefix ORDER BY n DESC, prefix''');
    final byBook = {
      if (rows.isNotEmpty)
        for (final row in db.db.select(
            'SELECT book_key,title,author,format FROM books WHERE is_deleted=0'))
          prefix(row['book_key'] as String): row
    };
    var total = 0, bytes = 0;
    final books = <Map<String, dynamic>>[];
    for (final row in rows) {
      final n = row['n'] as int, size = row['bytes'] as int;
      total += n;
      bytes += size;
      final book = byBook[row['prefix']];
      if (book == null) continue;
      books.add({
        'bookKey': book['book_key'],
        'title': book['title'],
        'author': book['author'],
        'format': book['format'],
        'count': n,
        'bytes': size
      });
    }
    return {
      'files': files,
      'databaseBytes': databaseBytes,
      'images': {'count': images['n'], 'bytes': images['bytes']},
      'translations': {
        'limit': limit,
        'count': total,
        'bytes': bytes,
        'books': books
      }
    };
  }
}
