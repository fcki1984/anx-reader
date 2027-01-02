part of 'service_log.dart';

// Each segment is a contiguous range of row IDs. Charge the exact UTF-8 bytes
// of one compact JSON array plus newline, excluding SQLite indexes and WAL.
// SQLite reuses freed pages without rewriting the remaining history.
const _segmentBytes = 1024 * 1024;
const _serializedSize = '''length(CAST(json_array(
  NEW.id, NEW.at_ms, NEW.category, NEW.status, NEW.duration_ms,
  NEW.http_status, NEW.code, NEW.severity, NEW.operation, NEW.trace
) AS BLOB))+1''';
const _trim = '''
  DELETE FROM segments WHERE first_id IN (
    SELECT first_id FROM segments ORDER BY first_id DESC
    LIMIT -1 OFFSET (SELECT capacity FROM settings)
  );
  DELETE FROM entries WHERE id < (SELECT min(first_id) FROM segments);
''';

class _LogStore {
  _LogStore(this.libraryPath, this.generation);
  final String libraryPath, generation;
  Database? _store;
  PreparedStatement? _write;
  bool closed = false, _clearing = false;

  Database get db {
    if (closed) throw const LogChanged();
    return _store ??= _open();
  }

  Database _open() {
    final sql = sqlite3.open(p.join(p.dirname(libraryPath), 'service_log.db'));
    try {
      sql.execute('''
        PRAGMA busy_timeout=250;
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA wal_autocheckpoint=32;
        PRAGMA secure_delete=ON;
        BEGIN IMMEDIATE;
        DROP TRIGGER IF EXISTS trim_entries;
        CREATE TABLE IF NOT EXISTS settings (
          generation TEXT PRIMARY KEY, enabled INTEGER NOT NULL
        );
      ''');
      final old = sql.select('SELECT * FROM settings').firstOrNull;
      final same = old?['generation'] == generation;
      if (!same) {
        // A previous generation may finish an in-flight job after a restore.
        // Verify against the current file before resetting the journal.
        final library = sqlite3.open(libraryPath, mode: OpenMode.readOnly);
        try {
          if (library
                  .select(
                      "SELECT value FROM server_meta WHERE key='generation'")
                  .single[0] !=
              generation) {
            throw const LogChanged();
          }
        } finally {
          library.dispose();
        }
        sql.execute('''
          DROP TABLE IF EXISTS entries;
          DROP TABLE IF EXISTS segments;
          DELETE FROM settings;
        ''');
        sql.execute('INSERT INTO settings (generation, enabled) VALUES (?,1)',
            [generation]);
      }
      if (!sql
          .select('PRAGMA table_info(settings)')
          .any((r) => r['name'] == 'capacity')) {
        sql.execute('''
          ALTER TABLE settings ADD COLUMN threshold INTEGER NOT NULL DEFAULT 1;
          ALTER TABLE settings ADD COLUMN capacity INTEGER NOT NULL DEFAULT 10;
          ALTER TABLE settings ADD COLUMN erased INTEGER NOT NULL DEFAULT 0;
        ''');
      }
      if (!same || old?['capacity'] == null) {
        final migrate =
            same && sql.select('PRAGMA table_info(entries)').isNotEmpty;
        if (migrate)
          sql.execute('ALTER TABLE entries RENAME TO legacy_entries');
        sql.execute('''
          CREATE TABLE entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT, at_ms INTEGER NOT NULL, category TEXT NOT NULL,
            status TEXT NOT NULL, duration_ms INTEGER NOT NULL, http_status INTEGER, code TEXT,
            level INTEGER, operation TEXT, trace TEXT,
            severity INTEGER GENERATED ALWAYS AS (
              coalesce(level, CASE status WHEN 'ok' THEN 1 WHEN 'cancelled' THEN 2 ELSE 3 END)
            ) VIRTUAL
          );
          CREATE TABLE segments (
            first_id INTEGER PRIMARY KEY, bytes INTEGER NOT NULL, count INTEGER NOT NULL
          );
          CREATE TRIGGER append_log AFTER INSERT ON entries BEGIN
            INSERT INTO segments(first_id, bytes, count)
            VALUES (coalesce((
              SELECT CASE WHEN bytes + $_serializedSize <= $_segmentBytes THEN first_id END
              FROM segments ORDER BY first_id DESC LIMIT 1
            ), NEW.id), $_serializedSize, 1)
            ON CONFLICT(first_id) DO UPDATE SET bytes=bytes+excluded.bytes, count=count+1;
          END;
        ''');
        if (migrate) {
          // One pass, including the old disabled journal. An existing library
          // can be larger than the new default. Never discard it on upgrade.
          sql.execute('''
            INSERT INTO entries(id,at_ms,category,status,duration_ms,http_status,code)
              SELECT id,at_ms,category,status,duration_ms,http_status,code
              FROM legacy_entries ORDER BY id;
            DROP TABLE legacy_entries;
            UPDATE settings SET capacity=max(capacity,(SELECT count(*) FROM segments));
          ''');
        }
        sql.execute('''
          CREATE INDEX log_trace ON entries(trace,id) WHERE trace IS NOT NULL;
          CREATE INDEX log_info ON entries(id) WHERE severity>=1;
          CREATE INDEX log_warning ON entries(id) WHERE severity>=2;
          CREATE INDEX log_error ON entries(id) WHERE severity>=3;
          CREATE TRIGGER rotate_log AFTER INSERT ON segments
            WHEN (SELECT count(*) FROM segments) > (SELECT capacity FROM settings)
            BEGIN $_trim END;
        ''');
      }
      // A shutdown may have interrupted clear() between deletion batches.
      if (same && old?['erased'] != null && old?['erased'] != 0) {
        sql.execute('DELETE FROM entries WHERE id<=?', [old?['erased']]);
      }
      sql.execute('COMMIT');
      return sql;
    } catch (_) {
      sql.dispose();
      rethrow;
    }
  }

  void close() {
    closed = true;
    _write?.dispose();
    _store?.dispose();
    _store = null;
  }

  bool append(List<Object?> values) {
    final insert = _write ??= db.prepare('''
      INSERT INTO entries(at_ms, category, status, duration_ms, http_status, code, level, operation, trace)
      SELECT ?,?,?,?,?,?,?,?,? FROM settings WHERE enabled=1 AND generation=? AND threshold<=?
    ''');
    insert.execute([...values, generation, values[6]]);
    return db.updatedRows == 1;
  }

  T _transaction<T>(T Function() run, {bool write = false}) {
    db.execute(write ? 'BEGIN IMMEDIATE' : 'BEGIN');
    try {
      final result = run();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  Row get _settings =>
      db.select('SELECT * FROM settings WHERE generation=?',
          [generation]).firstOrNull ??
      (throw const LogChanged());

  void configure({LogLevel? level, int? capacity}) {
    _transaction(() {
      final settings = _settings;
      if (level != null) {
        db.execute('UPDATE settings SET enabled=?,threshold=?', [
          level == LogLevel.off ? 0 : 1,
          level == LogLevel.off ? 1 : level.index
        ]);
      }
      if (capacity != null) {
        if (capacity < 1 || capacity > 9007199254740991)
          throw const FormatException();
        db.execute('UPDATE settings SET capacity=?', [capacity]);
        if (capacity < (settings['capacity'] as int)) db.execute(_trim);
      }
    }, write: true);
  }

  // First detach all old ranges atomically. AUTOINCREMENT ensures incoming
  // entries cannot reuse a cleared cursor, even when timestamps are equal.
  Future<void> clear() async {
    if (_clearing) throw const LogChanged();
    _clearing = true;
    try {
      final last = _transaction(() {
        final settings = _settings;
        final last =
            db.select('SELECT max(id) FROM entries').single[0] as int? ??
                settings['erased'] as int;
        db.execute('UPDATE settings SET erased=?', [last]);
        db.execute('DELETE FROM segments');
        return last;
      }, write: true);
      while (!closed) {
        db.execute('''DELETE FROM entries WHERE id IN
          (SELECT id FROM entries WHERE id<=? AND EXISTS
            (SELECT 1 FROM settings WHERE generation=?) LIMIT 2048)''',
            [last, generation]);
        if (db.updatedRows < 2048) break;
        await Future<void>.delayed(Duration.zero);
      }
      if (closed) throw const LogChanged();
      // Rotation reuses free pages. Only an explicit clear returns them to
      // the OS. By now only the new arrivals need to be copied.
      if (last > 0) db.execute('VACUUM');
      db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      _clearing = false;
    }
  }

  Map<String, Object> snapshot(
          {String? before, String? trace, String? since}) =>
      _transaction(() {
        final settings = _settings;
        final level = settings['enabled'] == 1
            ? LogLevel.values[settings['threshold'] as int]
            : LogLevel.off;
        final threshold = level == LogLevel.off ? 0 : level.index;
        String? revision;
        if (before == null && trace == null) {
          final first =
              db.select('SELECT min(first_id) FROM segments').single[0];
          if (first != null) {
            final last = db.select('SELECT max(id) FROM entries').single[0];
            revision = '$first.$last';
            if (since == '$revision.${level.label}.${settings['capacity']}') {
              return {'unchanged': true};
            }
          }
        }
        final where = [
          'id > ?',
          if (threshold > 0) 'severity >= $threshold',
          if (trace != null) 'trace = ?',
        ].join(' AND ');
        final args = [settings['erased'], if (trace != null) trace];
        int? cursor;
        if (before != null) {
          final pair = before.split('.');
          if (pair.length != 2) throw const FormatException();
          cursor = int.parse(pair.first);
          final at = int.parse(pair.last);
          if (cursor < 1 || at < 0) throw const FormatException();
          if (db.select(
              'SELECT 1 FROM entries WHERE $where AND id=? AND at_ms=?',
              [...args, cursor, at]).isEmpty) throw const LogChanged();
        }
        const limit = ServiceLog.pageSize;
        final rows = db.select('''
      SELECT e.*, e.trace IS NOT NULL AND EXISTS (
        SELECT 1 FROM entries AS t WHERE t.trace=e.trace
        AND t.id<>e.id AND t.id>? AND t.severity >= $threshold
      ) AS related FROM entries AS e WHERE $where
        ${cursor == null ? '' : trace == null ? 'AND id < ?' : 'AND id > ?'}
      ORDER BY id ${trace == null ? 'DESC' : 'ASC'} LIMIT ?
    ''', [settings['erased'], ...args, if (cursor != null) cursor, limit + 1]);
        final stats = db.select('''
      SELECT coalesce(sum(count),0) AS total, coalesce(sum(bytes),0) AS size,
        count(*) AS segments, (SELECT bytes FROM segments ORDER BY first_id DESC LIMIT 1) AS active
      FROM segments
    ''').single;
        return {
          if (revision != null) 'revision': revision,
          'enabled': level != LogLevel.off,
          'level': level.label,
          'capacityMb': settings['capacity'],
          'limit': limit,
          'total': stats['total'],
          'sizeBytes': stats['size'],
          'segments': stats['segments'],
          'activeBytes': stats['active'] ?? 0,
          if (rows.length > limit)
            'nextBefore':
                '${rows[limit - 1]['id']}.${rows[limit - 1]['at_ms']}',
          'entries': rows.take(limit).map(ServiceLog._entry).toList(),
        };
      });
}
