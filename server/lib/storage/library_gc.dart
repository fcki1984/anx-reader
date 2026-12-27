import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../db/schema.dart';

/// Offline maintenance only. Never bootstrap a database or consume the
/// pending_restore marker just to inspect a library or one of its snapshots.
abstract final class LibraryGc {
  static final _blobPath = RegExp(
      r'^(book|cover|source|font|bgimg|vector)/([0-9a-f]{2})/([0-9a-f]{64})(\.[a-z0-9]{1,8}|\.fb2\.zip)$');

  static String? _digestInPath(String path) {
    final match = _blobPath.firstMatch(path);
    if (match == null || !match[3]!.startsWith(match[2]!)) return null;
    return match[3];
  }

  static void _require(String path, FileSystemEntityType type) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != type) {
      throw FileSystemException('Missing or unsafe maintenance path', path);
    }
  }

  static void _offline(String path) {
    _require(path, FileSystemEntityType.file);
    for (final suffix in ['-wal', '-shm', '-journal']) {
      if (FileSystemEntity.typeSync('$path$suffix', followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('Stop all writers and close SQLite cleanly: $path');
      }
    }
  }

  static Database _read(String path) => sqlite3.open(
      File(path)
          .absolute
          .uri
          .replace(queryParameters: {'immutable': '1'}).toString(),
      uri: true,
      mode: OpenMode.readOnly);

  static Map<String, String> _check(Database db, {required bool backup}) {
    if (db.select('PRAGMA integrity_check').single.values.first != 'ok') {
      throw const FormatException('Damaged SQLite database');
    }
    final meta = {
      for (final r in db.select(
          "SELECT key,value FROM server_meta WHERE key IN "
          "('library_id','generation','schema_version','pending_restore','latest_seq')"))
        r['key'] as String: r['value'] as String
    };
    if (meta['schema_version'] != '$cloudSchemaVersion' ||
        (meta['library_id'] ?? '').isEmpty ||
        (meta['generation'] ?? '').isEmpty ||
        (backup
            ? meta['pending_restore'] != '1'
            : meta.containsKey('pending_restore'))) {
      throw const FormatException('Unexpected library or backup database');
    }
    if (db.select('''
      SELECT 1 FROM (
        SELECT file_sha256 AS sha FROM books
        UNION SELECT cover_sha256 FROM books
        UNION SELECT blob_sha256 FROM assets_registry
        UNION SELECT sha256 FROM book_sources
      ) refs LEFT JOIN blobs b ON refs.sha=b.sha256
      WHERE refs.sha IS NOT NULL AND b.sha256 IS NULL LIMIT 1
    ''').isNotEmpty) {
      throw const FormatException('Missing blob registration');
    }
    return meta;
  }

  static Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  static Future<List<String>> _backups(String root, List<String> extra) async {
    final paths = extra.map(p.absolute).toSet();
    final dir = Directory(p.join(root, 'backups'));
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      _require(dir.path, FileSystemEntityType.directory);
      await for (final entry in dir.list(recursive: true, followLinks: false)) {
        if (entry is Directory) continue;
        _require(entry.path, FileSystemEntityType.file);
        // All files in the server's SQLite backup tree must be accounted
        // for, even after an operator renames a snapshot.
        paths.add(entry.path);
      }
    }
    return paths.toList()..sort();
  }

  static Future<Map<String, dynamic>> run(String dataDir,
      {String? confirm, List<String> keepBackups = const []}) async {
    final root = p.normalize(p.absolute(dataDir));
    final blobs = p.join(root, 'blobs');
    final path = p.join(root, 'db', 'anx_cloud.db');
    for (final dir in [root, p.dirname(path), blobs]) {
      _require(dir, FileSystemEntityType.directory);
    }
    _offline(path);
    // Opening and closing another descriptor for this file while holding
    // SQLite's POSIX locks could release them.
    final databaseHash = await _hash(File(path));
    _offline(path);
    final db = confirm == null
        ? _read(path)
        : sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      if (confirm != null) {
        // Retain the writer lock through the unlink pass, including after
        // COMMIT. Uploads and backup commands must be stopped before gc.
        db.execute('PRAGMA locking_mode=EXCLUSIVE');
        db.execute('BEGIN EXCLUSIVE');
      }
      final meta = _check(db, backup: false);
      final cutoff = DateTime.now().millisecondsSinceEpoch -
          SyncBookRecord.retention.inMilliseconds;
      final keep = <String>{};
      final expired = <String>{};
      final missingOriginals = <String>{};
      var expiredBooks = 0;
      for (final row in db.select('''
        SELECT b.is_deleted, b.explicit_delete, b.deleted_at_ms, b.file_md5,
               b.file_sha256, b.cover_sha256, s.sha256 AS source
          FROM books b LEFT JOIN book_sources s USING(book_key)
      ''')) {
        final time = row['deleted_at_ms'];
        final eligible = row['is_deleted'] == 1 &&
            row['explicit_delete'] == 1 &&
            time is int &&
            time > 0 &&
            time <= cutoff;
        if (eligible) expiredBooks++;
        for (final field in ['file_sha256', 'cover_sha256', 'source']) {
          final digest = row[field] as String?;
          if (digest != null && digest.isNotEmpty) {
            (eligible ? expired : keep).add(digest);
          }
        }
        // The merge code may still bind an uploaded original by MD5.
        if (!eligible &&
            (row['file_sha256'] ?? '') == '' &&
            row['file_md5'] != null) {
          missingOriginals.add((row['file_md5'] as String).toLowerCase());
        }
      }
      for (final row in db.select('''
        SELECT blob_sha256 AS sha FROM assets_registry
        UNION SELECT sha256 FROM book_sources
              WHERE book_key NOT IN (SELECT book_key FROM books)
      ''')) {
        keep.add(row['sha'] as String);
      }

      final registered = <String, String>{};
      final expected = <String, int>{};
      void inventory(Database source, {required bool backup}) {
        for (final row in source.select('SELECT * FROM blobs')) {
          final digest = row['sha256'] as String;
          final relative = row['rel_path'] as String;
          if (_digestInPath(relative) != digest) {
            throw const FormatException('Unsafe registered content path');
          }
          final size = row['size_bytes'] as int;
          if (expected.putIfAbsent(relative, () => size) != size) {
            throw const FormatException('Conflicting file sizes in backup');
          }
          if (backup) {
            // A hot backup only copies SQLite. LibraryBackup also expects
            // every registered file, including otherwise unbound uploads.
            keep.add(digest);
          } else {
            registered[digest] = relative;
            if (row['kind'] == 'book' &&
                missingOriginals.contains(row['md5'])) {
              keep.add(digest);
            }
          }
        }
      }

      inventory(db, backup: false);
      final backups = <String, String>{};
      for (final snapshot in await _backups(root, keepBackups)) {
        _offline(snapshot);
        final copy = _read(snapshot);
        try {
          if (_check(copy, backup: true)['library_id'] != meta['library_id']) {
            throw const FormatException(
                'Backup belongs to a different library');
          }
          inventory(copy, backup: true);
          backups[snapshot] = await _hash(File(snapshot));
        } finally {
          copy.dispose();
        }
      }

      final candidates = <String, Map<String, Object>>{};
      var ignored = 0;
      var bytes = 0;
      await for (final entity
          in Directory(blobs).list(recursive: true, followLinks: false)) {
        if (entity is Directory) continue;
        _require(entity.path, FileSystemEntityType.file);
        final relative =
            p.split(p.relative(entity.path, from: blobs)).join('/');
        final digest = _digestInPath(relative);
        if (digest == null) {
          ignored++;
          continue;
        }
        final file = File(entity.path);
        final length = await file.length();
        final size = expected.remove(relative);
        if (size != null && size != length) {
          throw const FormatException('Incorrect registered file size');
        }
        if (await _hash(file) != digest) {
          throw const FormatException('Incorrect content checksum');
        }
        if (keep.contains(digest)) continue;
        if (missingOriginals.isNotEmpty &&
            relative.startsWith('book/') &&
            !registered.containsKey(digest) &&
            missingOriginals
                .contains((await md5.bind(file.openRead()).first).toString())) {
          continue;
        }
        bytes += length;
        candidates[relative] = {
          'bytes': length,
          'reason': expired.contains(digest) ? 'expired' : 'unreferenced',
        };
      }
      if (expected.isNotEmpty) {
        throw const FormatException(
            'Missing registered or retained backup file');
      }
      final paths = candidates.keys.toList()..sort();
      final plan = {
        'libraryId': meta['library_id'],
        'generation': meta['generation'],
        'latestSeq': meta['latest_seq'],
        'retainedBackups': backups,
        'expiredBooks': expiredBooks,
        'ignoredUnknownFiles': ignored,
        'candidateBytes': bytes,
        'candidates': {for (final name in paths) name: candidates[name]},
      };
      final fingerprint = sha256
          .convert(utf8.encode(jsonEncode([root, databaseHash, plan])))
          .toString();
      if (confirm != null) {
        if (confirm != fingerprint) {
          throw StateError('Library or plan changed. Review a new preview.');
        }
        // Remove only the bindings of files to be collected. Preserve the
        // tombstone, its version, reading metadata and every sync cursor.
        db.execute('CREATE TEMP TABLE gc_files (sha TEXT PRIMARY KEY)');
        for (final name in paths) {
          final digest = _digestInPath(name)!;
          if (registered[digest] == name) {
            db.execute('INSERT INTO gc_files VALUES (?)', [digest]);
          }
        }
        for (final column in ['file_sha256', 'cover_sha256']) {
          db.execute('UPDATE books SET $column=NULL WHERE is_deleted=1 '
              'AND $column IN (SELECT sha FROM gc_files)');
        }
        db.execute(
            'DELETE FROM book_sources WHERE sha256 IN (SELECT sha FROM gc_files)');
        db.execute(
            'DELETE FROM blobs WHERE sha256 IN (SELECT sha FROM gc_files)');
        db.execute('COMMIT');
        // If interrupted, the remaining files are unregistered. A fresh
        // preview discovers and validates them again without losing a book.
        for (final name in paths) {
          var file = blobs;
          for (final part in p.posix.split(name)) {
            file = p.join(file, part);
            _require(
                file,
                part == p.posix.basename(name)
                    ? FileSystemEntityType.file
                    : FileSystemEntityType.directory);
          }
          await File(file).delete();
        }
      }
      return {...plan, 'fingerprint': fingerprint, 'applied': confirm != null};
    } finally {
      db.dispose();
    }
  }
}
