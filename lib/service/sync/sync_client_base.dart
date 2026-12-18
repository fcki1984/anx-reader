import 'dart:io' as io;
import 'dart:typed_data';

import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

/// Thrown when a conditional remote write (`If-Match` / `If-None-Match: *`)
/// is rejected by the server with HTTP 412 Precondition Failed because another
/// client modified or created the remote resource concurrently.
class SyncPreconditionFailedException implements Exception {
  const SyncPreconditionFailedException(this.remotePath, [this.cause]);

  final String remotePath;
  final Object? cause;

  @override
  String toString() =>
      'SyncPreconditionFailedException(412) for $remotePath${cause != null ? ': $cause' : ''}';
}

/// Version metadata returned directly by an upload (PUT) or download (GET)
/// HTTP response so callers never adopt a raced post-hoc `PROPFIND` ETag.
class RemoteTransferMetadata {
  const RemoteTransferMetadata({
    this.eTag,
    this.mTime,
  });

  final String? eTag;
  final DateTime? mTime;
}

abstract class SyncClientBase {
  // Downloads use a temporary .part name, so check both endpoints.
  static bool isComicTransfer(String path, [String? otherPath]) =>
      path.toLowerCase().endsWith('.cbz') ||
      otherPath?.toLowerCase().endsWith('.cbz') == true;

  /// Normalizes a WebDAV ETag for comparison by stripping optional weak
  /// prefix (`W/` / `w/`) and surrounding double quotes.
  ///
  /// NOTE: When sending `If-Match` back to a server, keep the raw entity-tag
  /// header value intact; use [normalizeEtag] for equality comparison only.
  static String? normalizeEtag(String? raw) {
    var trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    if (trimmed.startsWith('W/') || trimmed.startsWith('w/')) {
      trimmed = trimmed.substring(2).trim();
    }
    if (trimmed.length >= 2 &&
        trimmed.startsWith('"') &&
        trimmed.endsWith('"')) {
      trimmed = trimmed.substring(1, trimmed.length - 1).trim();
    }
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Test connection to the remote server
  Future<void> ping();

  /// Test full capabilities (create, upload, download, delete)
  Future<void> testFullCapabilities();

  /// Create a directory at the given path
  Future<void> mkdirAll(String path);

  /// List files and directories in the given path
  Future<List<RemoteFile>> readDir(String path);

  /// Remove a file or directory
  Future<void> remove(String path);

  /// Check if a file or directory exists at the given path
  Future<bool> isExist(String path);

  /// Upload a file from local path to remote path.
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  });

  /// Download a file from remote path to local path
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  });

  /// Read a small remote file directly into memory. Returns `null` when the
  /// remote file does not exist (404).
  Future<Uint8List?> readBytes(String remotePath) async {
    final tempDir = await getAnxTempDir();
    final tempFile = io.File(
      p.join(
        tempDir.path,
        'sync_read_${DateTime.now().microsecondsSinceEpoch}.tmp',
      ),
    );
    try {
      await downloadFile(remotePath, tempFile.path);
      if (!await tempFile.exists()) return null;
      return await tempFile.readAsBytes();
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        return null;
      }
      rethrow;
    } on io.PathNotFoundException {
      return null;
    } finally {
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    }
  }

  /// Write small in-memory bytes to a remote path.
  Future<RemoteTransferMetadata?> writeBytes(
    String remotePath,
    Uint8List data, {
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    CancelToken? cancelToken,
  }) async {
    final tempDir = await getAnxTempDir();
    final tempFile = io.File(
      p.join(
        tempDir.path,
        'sync_write_${DateTime.now().microsecondsSinceEpoch}.tmp',
      ),
    );
    try {
      await tempFile.writeAsBytes(data, flush: true);
      return await uploadFile(
        tempFile.path,
        remotePath,
        replace: false,
        ifMatchEtag: ifMatchEtag,
        ifNoneMatchAny: ifNoneMatchAny,
        cancelToken: cancelToken,
      );
    } finally {
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    }
  }

  /// Move/rename a remote file atomically when supported by the server.
  /// Returns `true` if moved, `false` if unsupported by this client/server.
  Future<bool> moveFile(
    String fromRemotePath,
    String toRemotePath, {
    bool overwrite = true,
  }) async {
    return false;
  }

  /// Atomically writes small bytes via temp file + `MOVE` when supported,
  /// falling back transparently to direct `writeBytes` (`PUT`) otherwise.
  Future<RemoteTransferMetadata?> writeBytesAtomic(
    String remotePath,
    Uint8List data, {
    CancelToken? cancelToken,
  }) async {
    final cleanPath = remotePath.replaceFirst(RegExp(r'^/+'), '');
    final dir = p.posix.dirname(cleanPath);
    final base = p.posix.basename(cleanPath);
    final tmpName = '.tmp_${DateTime.now().microsecondsSinceEpoch}_$base';
    final tmpPath = (dir == '.' || dir.isEmpty) ? tmpName : '$dir/$tmpName';

    try {
      final meta = await writeBytes(
        tmpPath,
        data,
        cancelToken: cancelToken,
      );
      if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
      final moved = await moveFile(tmpPath, cleanPath, overwrite: true);
      if (moved) {
        return meta;
      }
      // MOVE unsupported -> clean up temp file and perform direct PUT.
      try {
        await remove(tmpPath);
      } catch (_) {}
    } catch (_) {
      try {
        await remove(tmpPath);
      } catch (_) {}
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    return await writeBytes(
      cleanPath,
      data,
      cancelToken: cancelToken,
    );
  }

  /// Safely read directory, create if not exists
  Future<List<RemoteFile>> safeReadDir(String path);

  /// Read file properties.
  ///
  /// Returns `null` ONLY when the remote server confirms the resource does not
  /// exist (HTTP 404). Transient server errors (503, 500), authentication /
  /// permission errors (401, 403), and network failures MUST be rethrown so
  /// callers never mistake an error for an empty remote library.
  Future<RemoteFile?> readProps(String path);

  /// Stream the current remote copy before evicting a local book. A listing
  /// or an opaque ETag alone cannot establish that the contents are equal.
  Future<String> bookSha256(String path, {required String? eTag}) =>
      throw UnsupportedError('Cannot verify a remote book on this provider');

  /// Get the protocol name for this client
  String get protocolName;

  /// Get configuration parameters for this client
  Map<String, dynamic> get config;

  /// Update configuration
  void updateConfig(Map<String, dynamic> newConfig);

  /// Check if the client is properly configured
  bool get isConfigured;
}
