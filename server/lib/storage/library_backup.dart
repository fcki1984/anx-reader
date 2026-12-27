import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import '../db/cloud_database.dart';
import '../services/service_vault.dart';

/// Operator-only cold recovery. The web backup button remains SQLite-only:
/// it must never expose the service vault key through the browser.
abstract final class LibraryBackup {
  static const _db = 'db/anx_cloud.db',
      _key = 'secrets/services.key',
      _auth = 'auth.json';
  static const _manifest = 'manifest.json';
  static const _schema = 1;

  static Future<Directory> _stage(String dest) async {
    if (FileSystemEntity.typeSync(dest, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('Destination must be a new directory');
    }
    await Directory(p.dirname(dest)).create(recursive: true);
    final dir = await Directory(p.dirname(dest)).createTemp('.anx-staging-');
    await _private(dir.path, '700');
    return dir;
  }

  static Future<void> _private(String path, String mode) async {
    if (Platform.isWindows) return;
    if ((await Process.run('chmod', [mode, path])).exitCode != 0)
      throw StateError('Cannot protect backup files');
  }

  static File _file(Directory root, String name) {
    final parts = p.posix.split(name);
    if (parts.isEmpty ||
        parts.contains('..') ||
        name.contains('\\') ||
        name.contains(':') ||
        p.posix.isAbsolute(name) ||
        p.posix.normalize(name) != name) {
      throw const FormatException('Invalid backup path');
    }
    var path = root.path;
    for (final part in parts) {
      path = p.join(path, part);
      if (FileSystemEntity.isLinkSync(path))
        throw const FormatException('Backup links are not allowed');
    }
    return File(path);
  }

  static Future<Map<String, dynamic>> _digest(File file) async => {
        'bytes': await file.length(),
        'sha256': (await sha256.bind(file.openRead()).first).toString(),
      };

  static Database _open(Directory root) {
    final f = _file(root, _db);
    return sqlite3.open(
        f.absolute.uri.replace(queryParameters: {'immutable': '1'}).toString(),
        uri: true,
        mode: OpenMode.readOnly);
  }

  // Derive what must be present from the actual snapshot, including assets and
  // recently deleted titles. Never trust a list of file names on its own.
  static Map<String, String?> _inventory(Directory root, Database db) {
    if (db.select('PRAGMA integrity_check').single.values.first != 'ok')
      throw const FormatException('Damaged SQLite');
    final meta = {
      for (final r in db.select('SELECT key,value FROM server_meta'))
        r['key']: r['value']
    };
    if (meta['pending_restore'] != '1' ||
        meta['library_id'] == null ||
        db.select('SELECT 1 FROM web_sessions LIMIT 1').isNotEmpty ||
        db
            .select('SELECT 1 FROM devices WHERE revoked_at_ms IS NULL LIMIT 1')
            .isNotEmpty) {
      throw const FormatException('Not a recovery snapshot');
    }
    final result = <String, String?>{_db: null};
    if (_file(root, _auth).existsSync()) {
      final hash =
          jsonDecode(_file(root, _auth).readAsStringSync())['passwordHash'];
      if (hash is! String ||
          hash.isEmpty ||
          meta['auth_hash'] != null && meta['auth_hash'] != hash)
        throw const FormatException('Inconsistent login configuration');
      result[_auth] = null;
    }
    if (meta['auth_hash'] != null && !result.containsKey(_auth)) {
      throw const FormatException('Missing login configuration');
    }
    final config = db.select(
        "SELECT payload_json FROM user_preferences WHERE pref_group='_cloud_services'");
    if (config.isNotEmpty) {
      final sealed = jsonDecode(config.single['payload_json'] as String);
      ServiceVault(root.path).open(sealed);
      result[_key] = null;
    } else if (_file(root, _key).existsSync()) {
      result[_key] = null;
    }
    final known = _catalogueOnly(db);
    for (final row in db.select(
        "SELECT book_key,file_md5,format FROM books WHERE is_deleted=0 AND (file_sha256 IS NULL OR file_sha256='')")) {
      if (row['format'] != 'cbz' ||
          row['file_md5'] == null ||
          row['book_key'] != 'md5:${row['file_md5']}' ||
          known[row['book_key']] != row['file_md5']) {
        throw const FormatException('Active books still lack originals');
      }
    }
    for (final r in db.select('''
      SELECT refs.sha,b.rel_path FROM (
        SELECT file_sha256 AS sha FROM books WHERE file_sha256 IS NOT NULL
        UNION SELECT cover_sha256 FROM books WHERE cover_sha256 IS NOT NULL
        UNION SELECT blob_sha256 FROM assets_registry
        UNION SELECT sha256 FROM book_sources
        UNION SELECT sha256 FROM blobs
      ) refs LEFT JOIN blobs b ON refs.sha=b.sha256
    ''')) {
      final sha = r['sha'] as String;
      final path = r['rel_path'];
      if (path is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(sha) ||
          !p.posix.basename(path).startsWith(sha))
        throw const FormatException('Missing registered blob');
      final name = 'blobs/$path';
      _file(root, name);
      result[name] = sha;
    }
    return result;
  }

  static Map<String, String> _catalogueOnly(Database db) {
    final rows =
        db.select("SELECT value FROM server_meta WHERE key='catalogue_only'");
    return rows.isEmpty
        ? const {}
        : Map<String, String>.from(jsonDecode(rows.single['value'] as String));
  }

  static Future<void> _copy(
      Directory source, Directory stage, String name) async {
    final file = _file(source, name);
    if (!file.existsSync())
      throw FormatException('Missing recovery file: $name');
    final out = _file(stage, name);
    out.parent.createSync(recursive: true);
    await file.copy(out.path);
    if (name == _key || name == _auth) await _private(out.path, '600');
  }

  static Future<void> create(CloudDatabase db, String destination) async {
    final source = Directory(p.dirname(p.dirname(db.dbPath)));
    final target = p.absolute(destination);
    final stage = await _stage(target);
    try {
      final snapshot = await db.createHotBackup(p.join(stage.path, 'db'));
      await snapshot.rename(_file(stage, _db).path);
      for (final name in [_auth, _key]) {
        if (_file(source, name).existsSync()) await _copy(source, stage, name);
      }
      final copy = _open(stage);
      late final Map<String, String?> inventory;
      late final Map<String, String> known;
      try {
        inventory = _inventory(stage, copy);
        known = _catalogueOnly(copy);
      } finally {
        copy.dispose();
      }
      final files = <String, dynamic>{};
      for (final item in inventory.entries) {
        if (item.value != null) await _copy(source, stage, item.key);
        final data = await _digest(_file(stage, item.key));
        if (item.value != null && item.value != data['sha256'])
          throw const FormatException('Blob checksum mismatch');
        files[item.key] = data;
      }
      await _file(stage, _manifest).writeAsString(
          jsonEncode({
            'version': _schema,
            'libraryId': db.libraryId,
            'files': files,
            if (known.isNotEmpty) 'catalogueOnly': known
          }),
          flush: true);
      if (Directory(target).existsSync())
        throw StateError('Destination changed');
      await stage.rename(target);
    } finally {
      if (stage.existsSync()) await stage.delete(recursive: true);
    }
  }

  static Future<void> restore(String directory, String destination) async {
    final source = Directory(p.absolute(directory));
    final target = p.absolute(destination);
    if (p.isWithin(p.canonicalize(directory), p.canonicalize(destination))) {
      throw StateError('Restore outside the recovery directory');
    }
    final manifest =
        jsonDecode(_file(source, _manifest).readAsStringSync()) as Map;
    if (manifest['version'] != _schema)
      throw const FormatException('Unsupported backup version');
    final files = manifest['files'] as Map;
    final stage = await _stage(target);
    try {
      for (final entry in files.entries) {
        final name = entry.key as String;
        if (!const {_db, _key, _auth}.contains(name) &&
            !name.startsWith('blobs/'))
          throw const FormatException('Unexpected file in manifest');
        await _copy(source, stage, name);
        final actual = await _digest(_file(stage, name));
        if (entry.value['bytes'] != actual['bytes'] ||
            entry.value['sha256'] != actual['sha256'])
          throw FormatException('Checksum mismatch: $name');
      }
      final copy = _open(stage);
      try {
        final inventory = _inventory(stage, copy);
        final id = copy
            .select("SELECT value FROM server_meta WHERE key='library_id'")
            .single['value'];
        final known = _catalogueOnly(copy);
        final expected = manifest['catalogueOnly'] as Map? ?? const {};
        if (known.length != expected.length ||
            known.entries.any((e) => expected[e.key] != e.value) ||
            manifest['libraryId'] != id ||
            inventory.length != files.length ||
            inventory.entries.any((e) =>
                !files.containsKey(e.key) ||
                e.value != null && files[e.key]['sha256'] != e.value)) {
          throw const FormatException('Incomplete recovery manifest');
        }
      } finally {
        copy.dispose();
      }
      if (Directory(target).existsSync())
        throw StateError('Destination changed');
      await stage.rename(target);
    } finally {
      if (stage.existsSync()) await stage.delete(recursive: true);
    }
  }
}
