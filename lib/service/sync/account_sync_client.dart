import 'dart:typed_data';

import 'package:anx_reader/models/remote_file.dart';
import 'package:dio/dio.dart';

import 'sync_client_base.dart';

/// A retained reference belongs to one login, even after switching A → B → A.
/// The underlying connection and its saved credentials never move to B.
class AccountSyncClient extends SyncClientBase {
  AccountSyncClient(this._connection, this._current, this._replace)
      : config = Map.unmodifiable(_connection.config);

  final SyncClientBase _connection;
  final bool Function() _current;
  final void Function(Map<String, dynamic>) _replace;

  void _check() {
    if (!_current()) throw StateError('WebDAV session changed');
  }

  Future<T> _run<T>(Future<T> Function() action) async {
    _check();
    try {
      return await action();
    } finally {
      // Discard both data and stale errors, including 404 and 412 replies.
      _check();
    }
  }

  ProgressCallback? _progress(ProgressCallback? callback) => callback == null
      ? null
      : (done, total) {
          if (_current()) callback(done, total);
        };

  @override
  final Map<String, dynamic> config;

  @override
  String get protocolName => _connection.protocolName;

  @override
  bool get isConfigured => _current() && _connection.isConfigured;

  @override
  void updateConfig(Map<String, dynamic> newConfig) {
    _check();
    _replace(newConfig);
  }

  @override
  Future<void> ping() => _run(_connection.ping);

  @override
  Future<void> testFullCapabilities() => _run(_connection.testFullCapabilities);

  @override
  Future<void> mkdirAll(String path) => _run(() => _connection.mkdirAll(path));

  @override
  Future<List<RemoteFile>> readDir(String path) =>
      _run(() => _connection.readDir(path));

  @override
  Future<List<RemoteFile>> safeReadDir(String path) =>
      _run(() => _connection.safeReadDir(path));

  @override
  Future<void> remove(String path) => _run(() => _connection.remove(path));

  @override
  Future<bool> isExist(String path) => _run(() => _connection.isExist(path));

  @override
  Future<RemoteFile?> readProps(String path) =>
      _run(() => _connection.readProps(path));

  @override
  Future<String> bookSha256(String path, {required String? eTag}) =>
      _run(() => _connection.bookSha256(path, eTag: eTag));

  @override
  Future<Uint8List?> readBytes(String remotePath) =>
      _run(() => _connection.readBytes(remotePath));

  @override
  Future<RemoteTransferMetadata?> writeBytes(
    String remotePath,
    Uint8List data, {
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    CancelToken? cancelToken,
  }) =>
      _run(() => _connection.writeBytes(remotePath, data,
          ifMatchEtag: ifMatchEtag,
          ifNoneMatchAny: ifNoneMatchAny,
          cancelToken: cancelToken));

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(
    String remotePath,
    Uint8List data, {
    CancelToken? cancelToken,
  }) =>
      _run(() => _connection.writeBytesAtomic(remotePath, data,
          cancelToken: cancelToken));

  @override
  Future<bool> moveFile(
    String fromRemotePath,
    String toRemotePath, {
    bool overwrite = true,
  }) =>
      _run(() => _connection.moveFile(fromRemotePath, toRemotePath,
          overwrite: overwrite));

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    ProgressCallback? onProgress,
  }) =>
      _run(() => _connection.downloadFile(remotePath, localPath,
          onProgress: _progress(onProgress)));

  @override
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) =>
      _run(() => _connection.uploadFile(localPath, remotePath,
          replace: replace,
          ifMatchEtag: ifMatchEtag,
          ifNoneMatchAny: ifNoneMatchAny,
          onProgress: _progress(onProgress),
          cancelToken: cancelToken));
}
