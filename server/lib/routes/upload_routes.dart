import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:uuid/uuid.dart';

import '../auth/auth_service.dart';
import '../auth/password_hasher.dart';
import '../db/cloud_database.dart';
import '../import/book_importer.dart';
import '../services/shelf_cabinets.dart';
import 'api_helpers.dart';
import 'edition_routes.dart';
import 'import_results.dart';
import 'library_routes.dart';
import 'sync_routes.dart';
import 'upload_body.dart';

const _defaultChunkSize = 8 << 20;
const _ttl = Duration(days: 1);
const _previewTtl = Duration(minutes: 10);
const _missing = UploadFailure(404, 'upload_not_found', 'Upload not found.');
const _invalid =
    UploadFailure(400, 'invalid_upload', 'Invalid upload metadata.');
const _conflict = UploadFailure(409, 'upload_conflict', 'Upload has changed.');
const _folderChanged =
    UploadFailure(409, 'group_changed', 'Folder has changed.');
const _writeFailure =
    UploadFailure(507, 'upload_write_failed', 'Cannot store this file.');
const _digestFailure =
    UploadFailure(400, 'sha256_mismatch', 'File checksum mismatch.');
final _sha = RegExp(r'^[a-f0-9]{64}$');
final _id = RegExp(r'^[A-Za-z0-9_-]{16,96}$');
final _taskId = RegExp(r'^[a-f0-9-]{36}$');

typedef _Json = Map<String, dynamic>;

class _Job {
  _Job(_Json row)
      : key = row['task'],
        owner = row['owner'],
        device = row['device_id'],
        cookie = row['via_cookie'] == 1,
        id = row['upload_id'],
        meta = jsonDecode(row['metadata']),
        received = Map<String, String>.from(jsonDecode(row['received'])),
        state = row['state'],
        outcome = row['outcome'] == null ? null : jsonDecode(row['outcome']),
        confirmation = row['confirmation'] == null
            ? null
            : jsonDecode(row['confirmation']),
        expires = row['expires_at_ms'];

  final String key, owner, device, id, state;
  final int expires;
  final bool cookie;
  final _Json meta;
  final _Json? outcome, confirmation;
  final Map<String, String> received;
  int get size => meta['sizeBytes'];
  int get chunkSize => meta['chunkSize'] ?? _defaultChunkSize;
  int get count => (size + chunkSize - 1) ~/ chunkSize;
  int length(int index) => min(chunkSize, size - index * chunkSize);
  bool get expired => expires <= DateTime.now().millisecondsSinceEpoch;

  Response response({int status = 200, bool storageFailure = false}) => jsonOk({
        'id': id,
        'purpose': meta['purpose'],
        'fileName': meta['fileName'],
        'sizeBytes': size,
        'chunkSize': chunkSize,
        'state': storageFailure
            ? 'failed'
            : state == 'receiving'
                ? 'processing'
                : state,
        if (storageFailure) ...{
          'status': _writeFailure.status,
          'error': _writeFailure.code,
          'message': _writeFailure.message,
          'retryable': true,
        },
        'received': [
          // A declared size can be far larger than the received set.
          for (final index in (received.keys.map(int.parse).toList()..sort()))
            {'index': index, 'sha256': received['$index']},
        ],
        if (state == 'failed') ...?outcome,
        if (state == 'completed' || state == 'preview')
          'result': {
            for (final entry in outcome!.entries)
              if (!entry.key.startsWith('_')) entry.key: entry.value,
          },
      }, status: status);
}

/// Resumable, independently verified requests. A server-generated key, never
/// the public id or user-provided file name, identifies a staging directory.
/// The SQLite row is both the accepted-parts manifest and the commit receipt.
class UploadRoutes {
  UploadRoutes(this.db, this.auth, this.library, this.sync, this.editions)
      : _root = Directory(p.join(library.blobStore.tmpRoot, 'uploads')) {
    _maintain(startup: true);
    _unsubscribe = auth.onCredentialsChanged(_maintain);
    _timer = Timer.periodic(const Duration(minutes: 10), (_) => _maintain());
  }

  final CloudDatabase db;
  final AuthService auth;
  final LibraryRoutes library;
  final SyncRoutes sync;
  final EditionRoutes editions;
  final Directory _root;
  late final Timer _timer;
  late final void Function() _unsubscribe;
  Future<void> _tail = Future.value();
  bool _closing = false;
  final _scheduled = <String>{};
  // If SQLite cannot even save an error, a status poll must still report
  // it without repeatedly assembling the same large file on a full disk.
  final _writeBlocked = <String>{};
  final _pending = <String, int>{};
  final _hashLanes = List<Future<void>>.filled(2, Future.value());
  int _nextLane = 0;

  Router get router {
    final r = Router();
    r.get('/api/uploads', _list);
    r.get('/api/import/results',
        (Request req) => ImportResults.list(db, library.blobStore, req));
    const base = '/api/uploads/<id>';
    r.put(base, (Request req, String id) => _handle(req, id, 'create'));
    r.get(base, (Request req, String id) => _handle(req, id, 'get'));
    r.delete(base, (Request req, String id) => _handle(req, id, 'cancel'));
    r.put(
        '$base/parts/<index>',
        (Request req, String id, String index) =>
            _handle(req, id, 'part', index));
    r.post(
        '$base/commit', (Request req, String id) => _handle(req, id, 'commit'));
    r.post('$base/confirm',
        (Request req, String id) => _handle(req, id, 'confirm'));
    return r;
  }

  Future<void> close() async {
    _closing = true;
    _timer.cancel();
    _unsubscribe();
    await Future.wait([_tail, ..._hashLanes]);
  }

  int _deadline([Duration ttl = _ttl]) =>
      DateTime.now().add(ttl).millisecondsSinceEpoch;
  Directory _dir(String key) => Directory(p.join(_root.path, key));
  File _part(String key, int index) =>
      File(p.join(_dir(key).path, '$index.chunk'));

  // Bind even a reissued token for the same native device to a fresh scope.
  // Never persist a bearer token, a session cookie or either token's digest.
  String _owner(String device, String credential, bool cookie) =>
      PasswordHasher.sha256Hex(jsonEncode(
          [db.libraryId, db.generation, device, cookie, credential]));

  String _requestOwner(Request req) {
    final who = requirePrincipal(req);
    final credential = who.sessionHash ??
        PasswordHasher.sha256Hex(
            req.headers['authorization']!.substring(7).trim());
    return _owner(who.deviceId, credential, who.viaCookie);
  }

  AuthPrincipal? _principal(_Job job) =>
      _authorized(job.device, job.cookie, job.owner);

  AuthPrincipal? _authorized(String device, bool cookie, String owner) {
    final rows = db.db.select('''
      SELECT d.device_name, d.platform, d.token_hash, s.session_hash
      FROM devices d LEFT JOIN web_sessions s ON d.device_id=s.device_id
        AND s.expires_at_ms>=?
      WHERE d.device_id=? AND d.revoked_at_ms IS NULL
    ''', [DateTime.now().millisecondsSinceEpoch, device]);
    for (final row in rows) {
      final token = row[cookie ? 'session_hash' : 'token_hash'] as String?;
      if (token != null && _owner(device, token, cookie) == owner) {
        return AuthPrincipal(
          deviceId: device,
          deviceName: row['device_name'] as String,
          platform: row['platform'] as String,
          viaCookie: cookie,
          sessionHash: cookie ? token : null,
        );
      }
    }
    return null;
  }

  _Job? _find(String where, List<Object?> args) {
    final row =
        db.db.select('SELECT * FROM uploads WHERE $where', args).firstOrNull;
    return row == null ? null : _Job(row);
  }

  _Job? _byKey(String key) => _find('task=?', [key]);

  // A library may be restored at the same address. Sharing a staged Web
  // import never grants access to an older generation, a blob or a bearer.
  String get _scope => jsonEncode([db.libraryId, db.generation]);

  _Job? _lookup(Request req, String owner, String id) {
    final own = _find('owner=? AND upload_id=?', [owner, id]);
    if (own != null || !requirePrincipal(req).viaCookie) return own;
    return _find(
        r"via_cookie=1 AND upload_id=? AND json_extract(metadata,'$._scope')=?",
        [id, _scope]);
  }

  Response _list(Request req) {
    if (!requirePrincipal(req).viaCookie) {
      return jsonError(403, 'web_only', 'Web session required.');
    }
    final rows = db.db.select(r'''
      SELECT u.*, g.name AS folder FROM uploads u
        LEFT JOIN groups g ON g.group_key=json_extract(metadata,'$.groupKey')
          AND g.is_deleted=0 AND g.create_time_iso=json_extract(metadata,'$.groupCreatedAt')
      WHERE via_cookie=1 AND expires_at_ms>? AND json_extract(metadata,'$._scope')=?
        AND state IN ('uploading','processing','blocked','preview')
      ORDER BY expires_at_ms DESC
    ''', [DateTime.now().millisecondsSinceEpoch, _scope]);
    final records = <_Json>[];
    for (final row in rows) {
      final job = _Job(row);
      final meta = job.meta;
      final group = meta['groupKey'];
      final repair = meta['repairKey'];
      records.add({
        'id': job.id,
        'target': {
          for (final key in const [
            'purpose',
            'groupKey',
            'groupCreatedAt',
            'cabinetPath',
            'repairKey',
            'bookKey',
            'bookVersion',
          ])
            if (meta[key] != null) key: meta[key],
          if (meta['purpose'] == 'import' && repair == null && group == null)
            'groupKey': 'group:root',
        },
        if (meta['cabinetPath'] != null)
          'folder': ShelfCabinets(db).destination(meta['cabinetPath'],
                CloudDatabase.inferFormat(meta['fileName'])) ?? '原书柜或丛书已移除'
        else if (row['folder'] != null) 'folder': row['folder'],
        'fileName': meta['fileName'],
        'sizeBytes': job.size,
        'chunkSize': job.chunkSize,
        if (meta['_contentKey'] != null) 'contentKey': meta['_contentKey'],
        'state': _blocked(job) ? 'blocked' : job.state,
        'receivedBytes': job.received.keys.fold<int>(
            0, (total, index) => total + job.length(int.parse(index))),
        'expiresAtMs': job.expires,
      });
    }
    return jsonOk({'records': records});
  }

  // Rebind only on an explicit continuation. Reads must never act on behalf
  // of the originating browser or turn an expired session into a live one.
  _Job _claim(Request req, _Job job, String owner, {String? contentKey}) {
    if (job.owner == owner &&
        (contentKey == null || job.meta['_contentKey'] != null)) {
      return job;
    }
    final who = requirePrincipal(req);
    if (!who.viaCookie ||
        !job.cookie ||
        job.meta['_scope'] != _scope ||
        !const {'uploading', 'preview', 'blocked'}.contains(job.state)) {
      throw _conflict;
    }
    if (_pending.containsKey(job.key) || _scheduled.contains(job.key)) {
      throw const UploadFailure(
          409, 'upload_busy', 'A chunk is still arriving.');
    }
    if (contentKey != null) job.meta['_contentKey'] = contentKey;
    db.db.execute(
        'UPDATE uploads SET owner=?, device_id=?, metadata=? WHERE task=?',
        [owner, who.deviceId, jsonEncode(job.meta), job.key]);
    return _byKey(job.key)!;
  }

  static _Json _parameters(_Job job) => {...job.meta}
    ..remove('_scope')
    ..remove('_contentKey');

  void _discard(String key, {bool partsOnly = false}) {
    if (!_taskId.hasMatch(key)) return;
    final dir = _dir(key);
    try {
      if (!dir.existsSync()) return;
      if (partsOnly) {
        for (final item in dir.listSync(followLinks: false)) {
          if (item is File && item.path.endsWith('.chunk')) item.deleteSync();
        }
      } else {
        dir.deleteSync(recursive: true);
      }
    } on FileSystemException {
      // The next sweep retries, including files still open on Windows.
    }
  }

  void _remove(String key) {
    db.db.execute('DELETE FROM uploads WHERE task=?', [key]);
    _writeBlocked.remove(key);
    _discard(key);
  }

  void _maintain({bool startup = false}) {
    try {
      _sweep(startup: startup);
    } on SqliteException {
      // Cleanup may fail on a full disk. Live requests check expiry and
      // credentials independently, and the next sweep will try again.
    }
  }

  void _sweep({required bool startup}) {
    // A large batch can leave many durable receipts. Never fetch the book
    // JSON or the part manifests simply to check their expiry and ownership.
    final owners = <String, bool>{};
    final live = <String>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    db.db.execute('DELETE FROM uploads WHERE expires_at_ms<=?', [now]);
    final scope = _scope;
    final rows = db.db.select(r'''
      SELECT task, owner, device_id, via_cookie, state,
        json_extract(metadata,'$._scope') AS web_scope
      FROM uploads ORDER BY expires_at_ms
    ''');
    for (final row in rows) {
      final key = row['task'] as String;
      final owner = row['owner'] as String;
      var state = row['state'];
      final cookie = row['via_cookie'] == 1;
      final authorized = owners[owner] ??=
          _authorized(row['device_id'] as String, cookie, owner) != null;
      var shared = cookie && row['web_scope'] == scope;
      if (startup && cookie && authorized && row['web_scope'] == null) {
        // Upgrade only old server rows whose owning credential belongs to
        // this library generation. Never read or recover a browser's storage.
        final job = _byKey(key)!;
        if (job.meta['purpose'] != 'blob') {
          shared = true;
          job.meta['_scope'] = scope;
          db.db.execute('UPDATE uploads SET metadata=? WHERE task=?',
              [jsonEncode(job.meta), key]);
          if (state == 'completed' || state == 'failed') {
            ImportResults.save(db, job.meta['fileName'], job.outcome!,
                edition: job.meta['purpose'] == 'edition',
                finishedAt: job.expires - _ttl.inMilliseconds);
          }
        }
      }
      if (state == 'receiving' &&
              (startup || _writeBlocked.contains(key) || !authorized) ||
          !authorized && !shared) {
        _remove(key);
        continue;
      }
      if (state == 'processing' && !authorized) {
        // Keep verified parts, but wait for an explicit, authorized commit.
        db.db.execute("UPDATE uploads SET state='blocked' WHERE task=?", [key]);
        state = 'blocked';
      }
      if (state == 'completed' || state == 'failed') continue;
      live.add(key);
      if (startup && state != 'preview') {
        final job = _byKey(key)!;
        // Confirmations use the staged preview, whose parts were discarded.
        // Other queued or blocked jobs can resume with only the missing parts.
        if (job.confirmation == null) {
          _reconcile(job);
          if (job.received.length != job.count) continue;
        }
      }
      if (state == 'processing') _schedule(key);
      if (state == 'preview') _discard(key, partsOnly: true);
    }
    _writeBlocked.retainAll(live);
    try {
      if (_root.existsSync()) {
        for (final item in _root.listSync(followLinks: false)) {
          final key = p.basename(item.path);
          if (item is Directory && !live.contains(key)) _discard(key);
        }
      }
    } on FileSystemException {
      // A broken staging directory must not prevent login or reading.
    }
  }

  // After restart, never claim a missing or truncated part. An interrupted
  // write has no manifest entry and can be discarded. The final stream also
  // rechecks the digest of every accepted part before promoting any file.
  void _reconcile(_Job job) {
    final dir = _dir(job.key);
    try {
      final count = job.received.length;
      job.received.removeWhere((raw, _) {
        final index = int.parse(raw);
        final part = _part(job.key, index);
        return !part.existsSync() || part.lengthSync() != job.length(index);
      });
      if (job.received.length != count ||
          job.state != 'uploading' && job.received.length != job.count) {
        db.db.execute(
            "UPDATE uploads SET state='uploading', received=? WHERE task=?",
            [jsonEncode(job.received), job.key]);
      }
      if (!dir.existsSync()) return;
      final keep = {for (final index in job.received.keys) '$index.chunk'};
      for (final item in dir.listSync(followLinks: false)) {
        if (item is File && !keep.contains(p.basename(item.path))) {
          item.deleteSync();
        }
      }
    } on FileSystemException {
      // A later upload will report an unavailable disk to its own client.
    }
  }

  static _Json _metadata(_Json body) {
    final purpose = body['purpose'];
    final name = body['fileName'];
    final size = body['sizeBytes'];
    final digest = body['sha256'];
    final chunkSize = body['chunkSize'];
    if (body.containsKey('chunkSize') &&
        (purpose == 'blob' ||
            chunkSize is! int ||
            chunkSize < 500000 ||
            chunkSize > (16 << 20))) {
      throw _invalid;
    }
    if (size is num && size > maxUploadBytes) throw uploadSizeUnrepresentable;
    if (name is! String ||
        name.trim().isEmpty ||
        name.contains(RegExp(r'[\x00-\x1f/\\]')) ||
        size is! int ||
        size <= 0 ||
        digest != null && (digest is! String || !_sha.hasMatch(digest))) {
      throw _invalid;
    }
    final allowed = switch (purpose) {
      'import' => ['groupKey', 'groupCreatedAt', 'cabinetPath', 'repairKey'],
      'edition' => ['bookKey', 'bookVersion'],
      'blob' => ['kind', 'bookKey'],
      _ => throw _invalid,
    };
    for (final field in allowed) {
      final value = body[field];
      if (field == 'groupCreatedAt') {
        if (value != null &&
            (value is! String ||
                value.length > 128 ||
                body['groupKey'] == null ||
                body['groupKey'] == 'group:root')) {
          throw _invalid;
        }
      } else if (field == 'bookVersion') {
        if (value is! int || value < 0) throw _invalid;
      } else if (value != null &&
          (value is! String || value.isEmpty || value.length > 2048)) {
        throw _invalid;
      }
    }
    if (purpose == 'blob') {
      if (digest == null ||
          !const {'book', 'cover', 'font', 'bgimg', 'vector'}
              .contains(body['kind'])) {
        throw _invalid;
      }
    } else {
      if (!BookImporter.supported(name)) {
        throw const UploadFailure(
            400, 'invalid_book', 'Unsupported book format.');
      }
      if (purpose == 'edition' &&
          (body['bookKey'] == null || name.toLowerCase().endsWith('.cbz'))) {
        throw const UploadFailure(
            400, 'invalid_edition', 'Unsupported edition.');
      }
      if (body['repairKey'] != null && body['groupKey'] != null) throw _invalid;
      if (body['cabinetPath'] != null &&
          (body['repairKey'] != null || body['groupKey'] != 'group:root')) throw _invalid;
    }
    final normalized = <String, dynamic>{
      'purpose': purpose,
      'fileName': name,
      'sizeBytes': size,
      if (chunkSize != null) 'chunkSize': chunkSize,
      if (digest != null) 'sha256': digest,
      for (final key in allowed)
        if (body[key] != null) key: body[key],
    };
    if (body.keys.any((key) => !normalized.containsKey(key))) throw _invalid;
    // Keep retries with an explicit default identical to pre-existing jobs.
    if (chunkSize == _defaultChunkSize) normalized.remove('chunkSize');
    return normalized;
  }

  // Pin older callers at first request. A resumed task must keep the original
  // target even if a different device has since created a namesake.
  void _pinFolder(_Json meta, _Job? prior) {
    final group = meta['groupKey'] as String?;
    final path = meta['cabinetPath'] as String?;
    if (prior != null && prior.meta['cabinetPath'] != path) throw _conflict;
    if (path != null && (prior == null || prior.state == 'uploading') &&
        ShelfCabinets(db).destination(path, CloudDatabase.inferFormat(meta['fileName'])) == null) {
      throw _folderChanged;
    }
    if (group == null || group == 'group:root') return;
    if (prior != null) {
      if (prior.meta['groupKey'] != group) throw _conflict;
      final original = prior.meta['groupCreatedAt'];
      if (original == null) throw _folderChanged;
      meta['groupCreatedAt'] ??= original;
      if (meta['groupCreatedAt'] != original) throw _folderChanged;
      if (prior.state != 'uploading') return;
    }
    final current = BookImporter.folderCreatedAt(db, group);
    if (current == null ||
        meta['groupCreatedAt'] != null && meta['groupCreatedAt'] != current) {
      throw _folderChanged;
    }
    meta['groupCreatedAt'] = current;
  }

  _Job _create(Request req, String owner, String id, _Json meta) {
    final who = requirePrincipal(req);
    final key = const Uuid().v4();
    if (who.viaCookie && meta['purpose'] != 'blob') {
      meta['_scope'] = _scope;
    }
    db.db.execute('''
      INSERT INTO uploads(task,owner,device_id,via_cookie,upload_id,metadata,expires_at_ms,state)
      VALUES (?,?,?,?,?,?,?,?)
    ''', [
      key,
      owner,
      who.deviceId,
      who.viaCookie ? 1 : 0,
      id,
      jsonEncode(meta),
      _deadline(),
      meta['_direct'] == true ? 'receiving' : 'uploading',
    ]);
    return _byKey(key)!;
  }

  /// Small browser imports keep the single raw POST and CloudBook response.
  /// Only an explicitly supplied id opts into durable receipt lookup. If the
  /// stream breaks before commit, the same id can start cleanly on retry.
  Future<Response> direct(Request req) async {
    _Job? started;
    try {
      final id = req.headers['x-anx-upload-id']!;
      final name = uploadName(req.headers['x-filename'] ?? '');
      final size = uploadSize(req.headers['x-anx-file-size'], maxUploadBytes);
      if (!_id.hasMatch(id) ||
          size == null ||
          (req.headers['content-type'] ?? '')
              .toLowerCase()
              .startsWith('multipart/')) {
        throw _invalid;
      }
      final params = req.url.queryParameters;
      final meta = _metadata({
        'purpose': 'import',
        'fileName': name,
        'sizeBytes': size,
        if (params.containsKey('groupKey')) 'groupKey': params['groupKey'],
        if (params.containsKey('cabinetPath')) 'cabinetPath': params['cabinetPath'],
        if (params.containsKey('groupCreatedAt'))
          'groupCreatedAt': params['groupCreatedAt'],
        if (params.containsKey('repairKey')) 'repairKey': params['repairKey'],
      });
      final owner = _requestOwner(req);
      final existing = _lookup(req, owner, id);
      _pinFolder(meta, existing?.expired == true ? null : existing);
      meta['_direct'] = true;
      if (existing != null &&
          !existing.expired &&
          !(existing.state == 'receiving' &&
              _writeBlocked.contains(existing.key))) {
        if (jsonEncode(_parameters(existing)) != jsonEncode(meta))
          throw _conflict;
        if (existing.state != 'completed') {
          throw const UploadFailure(
              409, 'upload_processing', 'Already processing.');
        }
        final digest = await sha256.bind(uploadBody(req, limit: size)).first;
        if (digest.toString() != existing.outcome!['_sha256']) throw _conflict;
        final receipt = _byKey(existing.key);
        if (receipt == null ||
            receipt.expired ||
            auth.authenticateRequest(req, touch: false) == null ||
            owner != _requestOwner(req)) throw _missing;
        return jsonOk(receipt.outcome!..remove('_sha256'));
      }
      if (existing != null) _remove(existing.key);
      final job = started = _create(req, owner, id, meta);
      final hash = _DigestSink();
      Stream<List<int>> verified() async* {
        final sink = sha256.startChunkedConversion(hash);
        await for (final data in uploadBody(req, limit: size)) {
          sink.add(data);
          yield data;
        }
        sink.close();
        _current(job.key);
      }

      void committed(_Json result) =>
          _finish(job, 'completed', {...result, '_sha256': hash.value});
      final response = await library.importBook(req.change(body: verified()),
          onCommitted: committed);
      if (response.statusCode < 300 && _byKey(job.key)?.state == 'receiving') {
        // An existing book creates a receipt without a library mutation.
        final json = await response.readAsString();
        committed(jsonDecode(json));
        return response.change(body: json);
      }
      if (job.cookie &&
          const {400, 409, 413, 415, 422}.contains(response.statusCode) &&
          hash.complete &&
          _byKey(job.key)?.state == 'receiving') {
        final error = response.context['anx.errorCode'];
        if (error is String) ImportResults.save(db, name, {'error': error});
      }
      return response;
    } on UploadFailure catch (e) {
      return e.response();
    } on SqliteException {
      return _writeFailure.response();
    } on IOException {
      return jsonError(400, 'upload_interrupted', 'Upload interrupted.');
    } finally {
      if (started != null) {
        try {
          if (_byKey(started.key)?.state == 'receiving') _remove(started.key);
        } on SqliteException {
          _writeBlocked.add(started.key);
        }
      }
    }
  }

  Future<Response> _handle(Request req, String id, String operation,
      [String? index]) async {
    try {
      if (!_id.hasMatch(id)) throw _invalid;
      final owner = _requestOwner(req);
      final body = operation == 'create' ||
              operation == 'confirm' ||
              operation == 'commit'
          ? await readJsonBody(req, maxBytes: 16384)
          : null;
      if (owner != _requestOwner(req) ||
          auth.authenticateRequest(req, touch: false) == null) {
        throw _missing;
      }
      var job = _lookup(req, owner, id);
      if (job != null && job.expired) {
        _remove(job.key);
        job = null;
      }
      if (operation == 'create') {
        final meta = _metadata(body!);
        _pinFolder(meta, job);
        if (job != null &&
            job.meta['groupKey'] == null &&
            meta['groupKey'] == 'group:root') {
          meta.remove('groupKey');
        }
        final contentKey = req.headers['x-anx-upload-content'];
        if (contentKey != null &&
            (!requirePrincipal(req).viaCookie ||
                meta['purpose'] == 'blob' ||
                !_sha.hasMatch(contentKey))) throw _invalid;
        if (job == null) {
          if (req.headers['if-match'] == '*') throw _missing;
          if (contentKey != null) meta['_contentKey'] = contentKey;
          return _create(req, owner, id, meta).response(status: 201);
        }
        if (jsonEncode(meta) != jsonEncode(_parameters(job))) throw _conflict;
        if (job.meta['_contentKey'] != null &&
            job.meta['_contentKey'] != contentKey) {
          throw const UploadFailure(
              409, 'chunk_conflict', 'File content has changed.');
        }
        if (job.state == 'uploading') {
          job = _claim(req, job, owner, contentKey: contentKey);
        }
      }
      if (job == null) throw _missing;
      if (job.state == 'receiving' && _writeBlocked.contains(job.key)) {
        throw _missing;
      }
      final blocked = _blocked(job);
      switch (operation) {
        case 'part':
          if (job.owner != owner) throw _conflict;
          return await _receive(req, job, index!);
        case 'cancel':
          if (!blocked &&
              (job.state == 'processing' || job.state == 'receiving')) {
            throw const UploadFailure(
                409, 'upload_processing', 'Already processing.');
          }
          _remove(job.key);
          return jsonOk({'cancelled': true});
        case 'commit':
          if (body!.isNotEmpty) throw _invalid;
          if (blocked)
            return _enqueue(_claim(req, job, owner), job.confirmation);
          if (job.state == 'uploading') {
            if (job.received.length != job.count) {
              throw const UploadFailure(
                  409, 'upload_incomplete', 'Missing chunks.');
            }
            return _enqueue(_claim(req, job, owner));
          }
        case 'confirm':
          if (blocked || job.state == 'preview') job = _claim(req, job, owner);
          return _confirm(job, body!);
      }
      if (blocked) return job.response(storageFailure: true);
      if (job.state == 'processing') _schedule(job.key);
      return job.response();
    } on UploadFailure catch (e) {
      return e.response();
    } on FormatException catch (error) {
      if (error.message == 'Body too large') {
        return jsonError(413, 'upload_metadata_too_large',
            'Upload request metadata exceeds 16 KiB.');
      }
      return _invalid.response();
    } on FileSystemException {
      return _writeFailure.response();
    } on SqliteException {
      return _writeFailure.response();
    } on IOException {
      return jsonError(400, 'upload_interrupted', 'Upload interrupted.');
    }
  }

  // Read back each closed part off the HTTP isolate. Bound parallel digest
  // work across all files so simultaneous uploads leave room for reading.
  static Future<String> _digestFile(String path) => Isolate.run(
      () async => (await sha256.bind(File(path).openRead()).first).toString());

  Future<String> _digestPart(String key, File file) async {
    final lane = _nextLane++ % _hashLanes.length;
    final previous = _hashLanes[lane];
    final done = Completer<void>();
    _hashLanes[lane] = done.future;
    try {
      await previous;
      _current(key);
      return await _digestFile(file.path);
    } on FileSystemException {
      _current(key);
      rethrow;
    } finally {
      done.complete();
    }
  }

  Future<Response> _receive(Request req, _Job job, String rawIndex) async {
    final index = int.tryParse(rawIndex);
    final digest = req.headers['x-anx-chunk-sha256'];
    if (index == null ||
        '$index' != rawIndex ||
        index < 0 ||
        index >= job.count ||
        digest == null ||
        !_sha.hasMatch(digest)) throw _invalid;
    void checkPrevious(_Job current) {
      final previous = current.received[rawIndex];
      if (previous != null && previous != digest) {
        throw const UploadFailure(
            409, 'chunk_conflict', 'This chunk has changed.');
      }
      if (previous == null && current.state != 'uploading') throw _conflict;
    }

    checkPrevious(job);
    final expected = job.length(index);
    final input = checkedUpload(uploadBody(req, limit: expected),
        limit: expected, expected: expected);
    // Duplicate requests never overwrite an accepted part. Verify their bytes
    // too, even if a stale retry reaches us after the commit has finished.
    if (job.received.containsKey(rawIndex)) {
      if ((await sha256.bind(input).first).toString() != digest)
        throw _digestFailure;
      final current = _current(job.key);
      return current.response(storageFailure: _blocked(current));
    }
    final active = _pending[job.key] ?? 0;
    if (active >= 8) {
      throw const UploadFailure(429, 'upload_busy', 'Retry this chunk later.');
    }
    _pending[job.key] = active + 1;
    final dir = _dir(job.key);
    final temp = File(p.join(dir.path, '.part-${const Uuid().v4()}'));
    try {
      dir.createSync(recursive: true);
      final out = await temp.open(mode: FileMode.write);
      try {
        await for (final data in input) {
          await out.writeFrom(data);
        }
        if (await out.length() != expected) throw _writeFailure;
        await out.flush();
      } finally {
        await out.close();
      }
      if (await _digestPart(job.key, temp) != digest) throw _digestFailure;
      // This synchronous section publishes one complete part, preserving any
      // other part accepted while this request was waiting for I/O.
      final current = _current(job.key);
      checkPrevious(current);
      if (!current.received.containsKey(rawIndex)) {
        temp.renameSync(_part(job.key, index).path);
        current.received[rawIndex] = digest;
        db.db.execute(
            'UPDATE uploads SET received=?, expires_at_ms=? WHERE task=?',
            [jsonEncode(current.received), _deadline(), job.key]);
      }
      return current.response(storageFailure: _blocked(current));
    } finally {
      if (_pending[job.key] == 1) {
        _pending.remove(job.key);
      } else {
        _pending[job.key] = _pending[job.key]! - 1;
      }
      try {
        if (temp.existsSync()) temp.deleteSync();
      } on FileSystemException {
        // A later sweep cleans incomplete writes.
      }
    }
  }

  bool _blocked(_Job job) =>
      job.state == 'blocked' ||
      job.state == 'processing' && _writeBlocked.contains(job.key);

  _Job _current(String key) {
    final job = _byKey(key);
    if (job == null || job.expired || _principal(job) == null) throw _missing;
    return job;
  }

  Response _confirm(_Job job, _Json body) {
    final relation = body['relation'];
    if (job.meta['purpose'] != 'edition' ||
        !const {'new', 'repair'}.contains(relation) ||
        body.keys.any((key) =>
            !const {'relation', 'copyProgress', 'copyNotes'}.contains(key)) ||
        body.containsKey('copyProgress') && body['copyProgress'] is! bool ||
        body.containsKey('copyNotes') && body['copyNotes'] is! bool)
      throw _invalid;
    final options = {
      'relation': relation,
      'copyProgress': body['copyProgress'] == true,
      'copyNotes': body['copyNotes'] == true,
    };
    if (job.confirmation != null) {
      if (jsonEncode(job.confirmation) != jsonEncode(options)) throw _conflict;
      if (_blocked(job)) return _enqueue(job, options);
      if (job.state == 'processing') _schedule(job.key);
      return job.response();
    }
    if (job.state != 'preview' || job.outcome?['relation'] != relation) {
      throw _conflict;
    }
    if ((options['copyNotes'] == true || options['copyProgress'] == true) &&
        job.outcome?['compatible'] != true) {
      throw const UploadFailure(
          400, 'incompatible_edition', 'Incompatible locators.');
    }
    return _enqueue(job, options);
  }

  Response _enqueue(_Job job, [_Json? options]) {
    db.db.execute(
        "UPDATE uploads SET state='processing', confirmation=?, expires_at_ms=? WHERE task=?",
        [options == null ? null : jsonEncode(options), _deadline(), job.key]);
    _writeBlocked.remove(job.key);
    _schedule(job.key);
    return _byKey(job.key)!.response(status: 202);
  }

  // Limit CPU- and storage-heavy finalization to a single file while network
  // transfers run concurrently. A restart requeues only uncommitted jobs.
  void _schedule(String key) {
    if (_writeBlocked.contains(key) || !_scheduled.add(key)) return;
    _tail = _tail.then((_) async {
      try {
        // Leave queued jobs in SQLite for the next process on shutdown.
        if (!_closing) await _process(key);
      } on SqliteException {
        _writeBlocked.add(key);
      } finally {
        _scheduled.remove(key);
      }
    });
  }

  Stream<List<int>> _assembled(_Job job) async* {
    final whole = job.meta['purpose'] != 'blob' && job.meta['sha256'] != null
        ? _DigestSink()
        : null;
    final total = whole == null ? null : sha256.startChunkedConversion(whole);
    for (var index = 0; index < job.count; index++) {
      final hash = _DigestSink();
      final sink = sha256.startChunkedConversion(hash);
      final input = _part(job.key, index).openRead();
      final length = job.length(index);
      await for (final data
          in checkedUpload(input, limit: length, expected: length)) {
        sink.add(data);
        total?.add(data);
        yield data;
      }
      sink.close();
      if (hash.value != job.received['$index']) throw _digestFailure;
    }
    total?.close();
    if (whole != null && whole.value != job.meta['sha256'])
      throw _digestFailure;
    _current(job.key);
  }

  Future<Response> _deliver(_Job job) async {
    final meta = job.meta;
    final key = meta['bookKey'] as String?;
    final name = meta['fileName'] as String;
    final who = _principal(job);
    if (who == null) throw _missing;
    final version = meta['bookVersion'] as int?;
    final dir = _dir(job.key);
    final edition = EditionRoutes.stagedFile(dir, name);
    final repair = job.confirmation?['relation'] == 'repair';
    Request request([Map<String, String> params = const {}]) => Request(
          'POST',
          Uri(
              scheme: 'http',
              host: 'localhost',
              path: '/api/uploads',
              queryParameters: params),
          context: {principalContextKey: who},
          headers: {
            'x-filename': Uri.encodeComponent(name),
            'x-anx-file-size': '${job.size}',
            if (version != null) 'x-anx-book-version': '$version',
          },
          body: repair ? _verifiedEdition(edition, job) : _assembled(job),
        );

    void committed(_Json result) => _finish(job, 'completed', result);

    switch (meta['purpose']) {
      case 'blob':
        return sync.putBlob(
            request({
              'kind': meta['kind'],
              if (key != null) 'bookKey': key,
            }),
            meta['sha256'],
            onCommitted: committed);
      case 'edition':
        if (job.confirmation == null) {
          return editions.preview(request(), Uri.encodeComponent(key!),
              staging: dir);
        }
        if (!edition.existsSync() || edition.lengthSync() != job.size) {
          throw const UploadFailure(409, 'expired_edition', 'Preview expired.');
        }
        if (!repair) {
          final preview = job.outcome!;
          return editions.saveEdition(request(),
              key: key!,
              version: version!,
              name: name,
              file: edition,
              expectedSha256: preview['_sha256'],
              expectedMd5: preview['_md5'],
              noteRevision: preview['_noteRevision'],
              compatible: preview['compatible'],
              progress: job.confirmation!['copyProgress'],
              notes: job.confirmation!['copyNotes'],
              onCommitted: committed);
        }
        if (db.getBook(key!)?.serverSeq != version) {
          throw const UploadFailure(409, 'book_changed', 'Reopen this book.');
        }
    }
    if (meta['groupKey'] != null &&
        meta['groupKey'] != 'group:root' &&
        meta['groupCreatedAt'] == null) throw _folderChanged;
    return library.importBook(
        request({
          if (meta['groupKey'] != null) 'groupKey': meta['groupKey'],
          if (meta['cabinetPath'] != null) 'cabinetPath': meta['cabinetPath'],
          if (meta['groupCreatedAt'] != null)
            'groupCreatedAt': meta['groupCreatedAt'],
          if (meta['repairKey'] != null) 'repairKey': meta['repairKey'],
          if (repair) 'repairKey': key!,
        }),
        repairVersion: repair ? version : null,
        onCommitted: committed);
  }

  Stream<List<int>> _verifiedEdition(File file, _Job job) async* {
    final hash = _DigestSink();
    final digest = sha256.startChunkedConversion(hash);
    await for (final data in file.openRead()) {
      digest.add(data);
      yield data;
    }
    digest.close();
    if (hash.value != job.outcome!['_sha256']) throw _digestFailure;
    _current(job.key);
  }

  // Called in the same SQLite transaction as every book or blob mutation.
  // Losing the HTTP acknowledgement or restarting cannot replay that write.
  void _finish(_Job job, String state, _Json outcome) {
    if (!const {'processing', 'receiving'}.contains(_current(job.key).state)) {
      throw _conflict;
    }
    if (job.cookie && job.meta['purpose'] != 'blob' && state != 'preview') {
      ImportResults.save(db, job.meta['fileName'], outcome,
          edition: job.meta['purpose'] == 'edition');
    }
    db.db.execute(
        'UPDATE uploads SET state=?, outcome=?, expires_at_ms=? WHERE task=?', [
      state,
      jsonEncode(outcome),
      _deadline(state == 'preview' ? _previewTtl : _ttl),
      job.key
    ]);
  }

  Future<void> _process(String key) async {
    try {
      final job = _current(key);
      if (job.state != 'processing') return;
      final response = await _deliver(job);
      final result = jsonDecode(await response.readAsString()) as _Json;
      if (response.statusCode >= 400) {
        throw UploadFailure(
            response.statusCode, result['error'], result['message']);
      }
      // Duplicate books and edition previews do not mutate the library.
      if (_byKey(key)?.state == 'processing') {
        final preview =
            job.meta['purpose'] == 'edition' && job.confirmation == null;
        _finish(job, preview ? 'preview' : 'completed', result);
      }
    } catch (e) {
      final failure = switch (e) {
        UploadFailure() => e,
        FileSystemException() || SqliteException() => _writeFailure,
        _ =>
          const UploadFailure(500, 'upload_failed', 'Could not finish upload.'),
      };
      try {
        final job = _byKey(key);
        if (job != null && job.state == 'processing') {
          if (job.expired ||
              _principal(job) == null && job.meta['_scope'] != _scope) {
            _remove(key);
          } else if (failure.status == 507 || _principal(job) == null) {
            // Preserve the verified parts or the original confirmed preview.
            // Only a new commit or the same confirmation may resume the work.
            db.db.execute(
                "UPDATE uploads SET state='blocked' WHERE task=?", [key]);
          } else {
            _finish(job, 'failed', {
              'status': failure.status,
              'error': failure.code,
              'message': failure.message,
            });
          }
        }
      } on SqliteException {
        _writeBlocked.add(key);
      }
    } finally {
      final state = _byKey(key)?.state;
      if (state != 'processing' && state != 'uploading' && state != 'blocked') {
        _discard(key, partsOnly: state == 'preview');
      }
    }
  }
}

class _DigestSink implements Sink<Digest> {
  late String value;
  bool complete = false;
  @override
  void add(Digest data) {
    value = data.toString();
    complete = true;
  }

  @override
  void close() {}
}
