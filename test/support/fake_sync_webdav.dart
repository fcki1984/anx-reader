import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/calibre_db_bridge.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

/// In-memory WebDAV server fake simulating real-world WsgiDAV / 坚果云 quirks
/// (including `PUT` returning NO ETag and NO Last-Modified).
class FakeSyncV2WebdavClient extends SyncClientBase {
  FakeSyncV2WebdavClient({
    this.omitPutMetadata = true,
  });

  final bool omitPutMetadata;
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final Set<String> dirs = <String>{};
  final Map<String, String> etags = <String, String>{};
  int _rev = 0;
  // The next runner sees precisely the same bytes and ETags. Fault injection
  // and the local connection are deliberately excluded.
  Map<String, dynamic> snapshot() => {
        'files': files.map((key, value) => MapEntry(key, base64Encode(value))),
        'directories': dirs.toList(),
        'etags': etags,
        'revision': _rev,
      };

  FakeSyncV2WebdavClient.restore(Map<String, dynamic> data)
      : omitPutMetadata = true {
    final encoded = Map<String, String>.from(data['files']);
    files.addAll(
        encoded.map((key, value) => MapEntry(key, base64Decode(value))));
    dirs.addAll(List<String>.from(data['directories']));
    etags.addAll(Map<String, String>.from(data['etags']));
    _rev = data['revision'];
  }

  bool failNextManifestWrite = false;
  bool offline = false;
  bool rejectCalibrePush = false;
  Future<void> Function()? afterFileListings;
  void Function()? duringVerification;
  final failWrites = <String>{};
  void Function()? onManifestWrite;
  Future<void> Function()? afterLocalRead;

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(
    String path,
    Uint8List data, {
    CancelToken? cancelToken,
  }) async {
    if (offline) throw const SocketException("Offline");
    if (failNextManifestWrite && path.endsWith('/manifest.json')) {
      failNextManifestWrite = false;
      throw const SocketException('Interrupted manifest upload');
    }
    if (failWrites.any(path.endsWith)) {
      throw const SocketException('Interrupted upload');
    }
    if (path.endsWith('/manifest.json')) onManifestWrite?.call();
    return super.writeBytesAtomic(path, data, cancelToken: cancelToken);
  }

  String _norm(String raw) =>
      raw.replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');

  void _ensureParents(String normPath) {
    final parts = normPath.split('/');
    var cur = '';
    for (var i = 0; i < parts.length - 1; i++) {
      cur = cur.isEmpty ? parts[i] : '$cur/${parts[i]}';
      dirs.add(cur);
    }
  }

  @override
  Future<void> ping() async {
    if (offline) throw const SocketException('Offline');
  }

  @override
  Future<void> testFullCapabilities() async {}

  @override
  Future<void> mkdirAll(String path) async {
    final norm = _norm(path);
    if (norm.isEmpty) return;
    final parts = norm.split('/');
    var cur = '';
    for (final part in parts) {
      cur = cur.isEmpty ? part : '$cur/$part';
      dirs.add(cur);
    }
  }

  @override
  Future<bool> isExist(String path) async {
    final norm = _norm(path);
    return files.containsKey(norm) || dirs.contains(norm);
  }

  @override
  Future<List<RemoteFile>> readDir(String path) async {
    final norm = _norm(path);
    final prefix = norm.isEmpty ? '' : '$norm/';
    final seenNames = <String>{};
    final out = <RemoteFile>[];

    for (final d in dirs) {
      if (!d.startsWith(prefix) || d == norm) continue;
      final rest = d.substring(prefix.length);
      final first = rest.split('/').first;
      if (first.isNotEmpty && seenNames.add('dir:$first')) {
        out.add(RemoteFile(
          path: '$prefix$first',
          name: first,
          isDir: true,
        ));
      }
    }
    for (final entry in files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final rest = entry.key.substring(prefix.length);
      if (rest.contains('/')) {
        final first = rest.split('/').first;
        if (first.isNotEmpty && seenNames.add('dir:$first')) {
          out.add(RemoteFile(
            path: '$prefix$first',
            name: first,
            isDir: true,
          ));
        }
      } else if (rest.isNotEmpty && seenNames.add('file:$rest')) {
        out.add(RemoteFile(
          path: entry.key,
          name: rest,
          isDir: false,
          size: entry.value.length,
          eTag: etags[entry.key],
          mTime: DateTime.now(),
        ));
      }
    }
    return out;
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    if (path == 'anx/sync_v2/devices') {
      final hook = afterLocalRead;
      afterLocalRead = null;
      await hook?.call();
    }
    await mkdirAll(path);
    final listed = await readDir(path);
    if (_norm(path) == 'anx/data/cover') {
      final hook = afterFileListings;
      afterFileListings = null;
      await hook?.call();
    }
    return listed;
  }

  @override
  Future<RemoteFile?> readProps(String path) async {
    if (offline) throw const SocketException('Offline');
    final norm = _norm(path);
    final data = files[norm];
    if (data != null) {
      return RemoteFile(
        path: norm,
        name: p.posix.basename(norm),
        isDir: false,
        size: data.length,
        eTag: etags[norm],
        mTime: DateTime.now(),
      );
    }
    if (dirs.contains(norm)) {
      return RemoteFile(
        path: norm,
        name: p.posix.basename(norm),
        isDir: true,
      );
    }
    return null;
  }

  @override
  Future<String> bookSha256(String path, {required String? eTag}) async {
    await ping();
    duringVerification?.call();
    return sha256.convert(files[_norm(path)]!).toString();
  }

  @override
  Future<void> remove(String path) async {
    final norm = _norm(path);
    files.remove(norm);
    etags.remove(norm);
  }

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    final data = files[_norm(remotePath)];
    return data == null ? null : Uint8List.fromList(data);
  }

  @override
  Future<RemoteTransferMetadata?> writeBytes(
    String remotePath,
    Uint8List data, {
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    CancelToken? cancelToken,
  }) async {
    final norm = _norm(remotePath);
    if (ifNoneMatchAny && files.containsKey(norm)) {
      throw SyncPreconditionFailedException(norm);
    }
    if (ifMatchEtag != null && ifMatchEtag.isNotEmpty) {
      final cur = SyncClientBase.normalizeEtag(etags[norm]);
      final expected = SyncClientBase.normalizeEtag(ifMatchEtag);
      if (cur != expected) {
        throw SyncPreconditionFailedException(norm);
      }
    }
    _ensureParents(norm);
    files[norm] = Uint8List.fromList(data);
    _rev++;
    final newEtag = '"etag_$_rev"';
    etags[norm] = newEtag;
    if (omitPutMetadata) {
      return const RemoteTransferMetadata(eTag: null, mTime: null);
    }
    return RemoteTransferMetadata(eTag: newEtag, mTime: DateTime.now());
  }

  @override
  Future<bool> moveFile(
    String fromRemotePath,
    String toRemotePath, {
    bool overwrite = true,
  }) async {
    final from = _norm(fromRemotePath);
    final to = _norm(toRemotePath);
    final bytes = files.remove(from);
    if (bytes == null) return false;
    final tag = etags.remove(from);
    _ensureParents(to);
    files[to] = bytes;
    if (tag != null) etags[to] = tag;
    return true;
  }

  @override
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (rejectCalibrePush && remotePath == CalibreDbBridge.remoteDbPath) {
      throw SyncPreconditionFailedException(remotePath);
    }
    if (failWrites.any(remotePath.endsWith)) {
      throw const SocketException('Interrupted upload');
    }
    final bytes = await File(localPath).readAsBytes();
    return writeBytes(
      remotePath,
      bytes,
      ifMatchEtag: ifMatchEtag,
      ifNoneMatchAny: ifNoneMatchAny,
      cancelToken: cancelToken,
    );
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final norm = _norm(remotePath);
    final bytes = files[norm];
    if (bytes == null) {
      throw DioException(
        requestOptions: RequestOptions(path: norm),
        response: Response(
          requestOptions: RequestOptions(path: norm),
          statusCode: 404,
        ),
      );
    }
    final target = File(localPath);
    if (!target.parent.existsSync()) {
      target.parent.createSync(recursive: true);
    }
    await target.writeAsBytes(bytes, flush: true);
    return RemoteTransferMetadata(eTag: etags[norm], mTime: DateTime.now());
  }

  @override
  String get protocolName => 'FakeWebDAV';

  @override
  Map<String, dynamic> get config =>
      const {'url': 'http://fake.local/webdav', 'username': 'reader'};

  @override
  void updateConfig(Map<String, dynamic> newConfig) {}

  @override
  bool get isConfigured => true;
}
