import 'package:anx_reader/models/remote_file.dart';
import 'package:dio/dio.dart';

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
  /// Test connection to the remote server
  Future<void> ping();

  /// Test full capabilities (create, upload, download, delete)
  /// This performs a comprehensive test by:
  /// 1. Creating a test directory
  /// 2. Uploading a test file
  /// 3. Downloading and verifying content
  /// 4. Cleaning up test files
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
  ///
  /// When [ifMatchEtag] is provided, sends `If-Match: <etag>` and skips any
  /// pre-delete so the server atomically rejects concurrent overwrites (412).
  /// When [ifNoneMatchAny] is true, sends `If-None-Match: *` and skips any
  /// pre-delete so creation fails (412) if another client already created it.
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

  /// Safely read directory, create if not exists
  Future<List<RemoteFile>> safeReadDir(String path);

  /// Read file properties.
  ///
  /// Returns `null` ONLY when the remote server confirms the resource does not
  /// exist (HTTP 404). Transient server errors (503, 500), authentication /
  /// permission errors (401, 403), and network failures MUST be rethrown so
  /// callers never mistake an error for an empty remote library.
  Future<RemoteFile?> readProps(String path);

  /// Get the protocol name for this client
  String get protocolName;

  /// Get configuration parameters for this client
  Map<String, dynamic> get config;

  /// Update configuration
  void updateConfig(Map<String, dynamic> newConfig);

  /// Check if the client is properly configured
  bool get isConfigured;
}
