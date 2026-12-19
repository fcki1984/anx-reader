import 'dart:async';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:webdav_client/webdav_client.dart';

class WebdavClient extends SyncClientBase {
  late Client _client;
  late Map<String, dynamic> _config;
  final Set<String> _ensuredDirs = <String>{};

  static bool _isRetryableDioError(DioException e) {
    final code = e.response?.statusCode;
    if (code != null) {
      return code == 429 || code == 502 || code == 503 || code == 504;
    }
    return e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout;
  }

  Future<T> _retryTransient<T>(
    Future<T> Function() action, {
    int maxAttempts = 3,
  }) async {
    var attempt = 0;
    while (true) {
      try {
        return await action();
      } on DioException catch (e) {
        attempt++;
        if (attempt >= maxAttempts || !_isRetryableDioError(e)) {
          rethrow;
        }
        final delayMs = 350 * (1 << (attempt - 1));
        AnxLog.warning(
          'WebDAV transient error (status=${e.response?.statusCode}, type=${e.type}), retrying in ${delayMs}ms ($attempt/$maxAttempts)',
        );
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
    }
  }

  WebdavClient({
    required String url,
    required String username,
    required String password,
  }) {
    _config = {
      'url': url,
      'username': username,
      'password': password,
    };
    _initClient();
  }

  void _initClient() {
    _client = newClient(
      _config['url'],
      user: _config['username'],
      password: _config['password'],
      debug: false,
    )
      ..setHeaders({
        'accept-charset': 'utf-8',
        'Content-Type': 'application/octet-stream'
      })
      ..setConnectTimeout(8000);

    // Apply opt-in custom CA / self-signed trust to the WebDAV Dio client.
    // HttpOverrides covers most HttpClient usage; set adapter explicitly too.
    if (Prefs().trustUserCertificates) {
      _client.c.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = io.HttpClient();
          final configured = Uri.parse(_config['url'] as String);
          client.badCertificateCallback = (io.X509Certificate cert, String host,
                  int port) =>
              host.toLowerCase() == configured.host && port == configured.port;
          return client;
        },
      );
    }
  }

  @override
  Future<void> ping() async {
    int count = 0;
    while (count < 3) {
      try {
        await _client.ping();
        return;
      } catch (e) {
        AnxLog.warning('WebDAV ping failed, retrying... ($count)');
        count++;
        if (count >= 3) {
          AnxLog.severe(
              'WebDAV ping failed after 3 attempts: ${e.runtimeType}');
          rethrow;
        }
      }
    }
  }

  @override
  Future<void> testFullCapabilities() async {
    const testDir = 'anx/.test';
    const testFile = '$testDir/test.txt';
    io.File? localTestFile;
    io.File? downloadTestFile;

    try {
      AnxLog.info('WebDAV full test: Starting comprehensive test');

      // 1. Create local temporary test file
      final tempDir = await getAnxTempDir();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      localTestFile = io.File('${tempDir.path}/webdav_test_$timestamp.txt');

      final testContent = 'Anx Reader WebDAV Test\n'
          'Test Time: ${DateTime.now()}\n'
          'Platform: ${AnxPlatform.type.name}\n'
          'Timestamp: $timestamp\n';

      await localTestFile.writeAsString(testContent);
      AnxLog.info('WebDAV full test: Created local test file');

      // 2. Create remote test directory
      try {
        await mkdirAll(testDir);
        AnxLog.info('WebDAV full test: Created remote directory');
      } catch (e) {
        AnxLog.severe(
            'WebDAV full test: Failed to create directory: ${e.runtimeType}');
        throw Exception('Failed to create test directory');
      }

      // 3. Upload test file
      try {
        await uploadFile(localTestFile.path, testFile, replace: true);
        AnxLog.info('WebDAV full test: Uploaded test file');
      } catch (e) {
        AnxLog.severe(
            'WebDAV full test: Failed to upload file: ${e.runtimeType}');
        throw Exception('Failed to upload test file');
      }

      // 4. Download and verify content
      try {
        downloadTestFile =
            io.File('${tempDir.path}/webdav_download_test_$timestamp.txt');
        await downloadFile(testFile, downloadTestFile.path);
        final downloadedContent = await downloadTestFile.readAsString();
        AnxLog.info('WebDAV full test: Downloaded test file');

        if (downloadedContent != testContent) {
          AnxLog.severe(
              'WebDAV full test: Content mismatch\nExpected: $testContent\nGot: $downloadedContent');
          throw Exception('Test file content mismatch, data integrity issue');
        }
        AnxLog.info('WebDAV full test: Content verification passed');
      } catch (e) {
        if (e.toString().contains('content mismatch')) {
          rethrow;
        }
        AnxLog.severe(
            'WebDAV full test: Failed to download file: ${e.runtimeType}');
        throw Exception('Failed to download test file');
      }

      // 5. Delete remote test file
      try {
        await remove(testFile);
        AnxLog.info('WebDAV full test: Deleted remote test file');
      } catch (e) {
        AnxLog.warning(
            'WebDAV full test: Failed to delete test file: ${e.runtimeType}');
        // Don't throw here, test is essentially successful
      }

      // 6. Try to delete test directory (may fail if not empty, that's ok)
      try {
        await remove(testDir);
        AnxLog.info('WebDAV full test: Deleted test directory');
      } catch (e) {
        AnxLog.info(
            'WebDAV full test: Could not delete test directory (may not be empty)');
        // Ignore error - directory might not be empty or already deleted
      }

      // 7. Clean up local files
      if (await localTestFile.exists()) {
        await localTestFile.delete();
      }
      if (await downloadTestFile.exists()) {
        await downloadTestFile.delete();
      }

      AnxLog.info('WebDAV full test: All tests passed successfully');
    } catch (e) {
      // Clean up resources on error
      try {
        if (localTestFile != null && await localTestFile.exists()) {
          await localTestFile.delete();
        }
        if (downloadTestFile != null && await downloadTestFile.exists()) {
          await downloadTestFile.delete();
        }
      } catch (cleanupError) {
        AnxLog.warning(
            'WebDAV full test: Cleanup error: ${cleanupError.runtimeType}');
      }
      rethrow;
    }
  }

  @override
  Future<void> mkdirAll(String path) async {
    final normalized = path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty || _ensuredDirs.contains(normalized)) {
      return;
    }
    await _retryTransient(() => _client.mkdirAll(normalized));
    _ensuredDirs.add(normalized);
  }

  @override
  Future<bool> isExist(String path) async {
    return (await readProps(path)) != null;
  }

  @override
  Future<List<RemoteFile>> readDir(String path) async {
    return _retryTransient(() async {
      return (await _client.readDir(path))
          .map((file) => file.toRemoteFile())
          .toList();
    });
  }

  @override
  Future<RemoteFile?> readProps(String path) async {
    return _retryTransient(() async {
      try {
        return (await _client.readProps(path)).toRemoteFile();
      } on DioException catch (e) {
        if (e.response?.statusCode == 404) {
          return null;
        }
        rethrow;
      }
    });
  }

  @override
  Future<String> bookSha256(String path, {required String? eTag}) {
    return _retryFileTransfer(SyncClientBase.isComicTransfer(path),
        (token) async {
      final response = await _client.c.req<ResponseBody>(
        _client,
        'GET',
        _safeEncodePath(path),
        optionsHandler: (options) {
          options.responseType = ResponseType.stream;
          options.validateStatus = (int? status) => status == 200;
          options.receiveDataWhenStatusError = false;
          if (eTag != null && eTag.startsWith('"')) {
            options.headers?['If-Match'] = eTag;
          }
        },
        cancelToken: token,
      );
      final digest = await sha256.bind(response.data!.stream).first;
      if (token != null && token.isCancelled) throw token.cancelError!;
      return digest.toString();
    });
  }

  @override
  Future<void> remove(String path) async {
    await _retryTransient(() => _client.remove(path));
  }

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    final encodedPath = _safeEncodePath(remotePath);
    final comic = SyncClientBase.isComicTransfer(remotePath);
    return _retryFileTransfer(comic, (token) async {
      try {
        final bytes = await _client.read(encodedPath, cancelToken: token);
        return Uint8List.fromList(bytes);
      } on DioException catch (e) {
        if (e.response?.statusCode == 404) {
          return null;
        }
        rethrow;
      }
    });
  }

  @override
  Future<RemoteTransferMetadata?> writeBytes(
    String remotePath,
    Uint8List data, {
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    CancelToken? cancelToken,
  }) async {
    final encodedPath = _safeEncodePath(remotePath);
    final normalizedEtag = ifMatchEtag?.trim();
    final comic = SyncClientBase.isComicTransfer(remotePath);
    Map<String, String>? headers;
    if (ifNoneMatchAny || (comic && (normalizedEtag ?? '').isEmpty)) {
      headers = const {'If-None-Match': '*'};
    } else if (normalizedEtag != null && normalizedEtag.isNotEmpty) {
      headers = {'If-Match': normalizedEtag};
    }

    return _retryFileTransfer(comic, (token) async {
      try {
        final meta = await _client.write(
          encodedPath,
          data,
          headers: headers,
          cancelToken: token,
        );
        return RemoteTransferMetadata(eTag: meta.eTag, mTime: meta.mTime);
      } on DioException catch (e) {
        if (e.response?.statusCode == 412) {
          throw SyncPreconditionFailedException(remotePath, e);
        }
        rethrow;
      }
    }, cancelToken);
  }

  @override
  Future<bool> moveFile(
    String fromRemotePath,
    String toRemotePath, {
    bool overwrite = true,
  }) async {
    final encodedFrom = _safeEncodePath(fromRemotePath);
    final encodedTo = _safeEncodePath(toRemotePath);
    try {
      await _retryTransient(
        () => _client.rename(encodedFrom, encodedTo, overwrite),
      );
      return true;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 405 || code == 501 || code == 403 || code == 400) {
        return false;
      }
      rethrow;
    }
  }

  Future<T> _retryFileTransfer<T>(
    bool comic,
    Future<T> Function(CancelToken?) action, [
    CancelToken? cancelToken,
  ]) async {
    if (!comic) {
      return _retryTransient(() {
        if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
        return action(cancelToken);
      });
    }
    final token = cancelToken ?? CancelToken();
    final prefs = Prefs();
    void checkPermission() {
      if (!prefs.allowsComicFilesFor(_config)) {
        token.cancel('Comic file sync disabled');
      }
    }

    prefs.addListener(checkPermission);
    try {
      return await _retryTransient(() {
        checkPermission();
        if (token.isCancelled) throw token.cancelError!;
        return action(token);
      });
    } finally {
      prefs.removeListener(checkPermission);
    }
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
    final encodedPath = _safeEncodePath(remotePath);
    final comic = SyncClientBase.isComicTransfer(remotePath, localPath);
    final normalizedEtag = ifMatchEtag?.trim();
    // The remote listing can be stale. Never pre-delete an existing comic.
    if (comic && (normalizedEtag ?? '').isEmpty) ifNoneMatchAny = true;
    final isConditionalWrite =
        ifNoneMatchAny || (normalizedEtag != null && normalizedEtag.isNotEmpty);

    // Never pre-delete on conditional writes (e.g. database snapshots): let
    // the WebDAV server enforce If-Match / If-None-Match atomically on PUT.
    if (replace && !isConditionalWrite) {
      try {
        await remove(encodedPath);
      } catch (e) {
        AnxLog.severe('Failed to remove file\n${e.runtimeType}');
      }
    }

    Map<String, String>? headers;
    if (ifNoneMatchAny) {
      headers = const {'If-None-Match': '*'};
    } else if (normalizedEtag != null && normalizedEtag.isNotEmpty) {
      headers = {'If-Match': normalizedEtag};
    }

    return _retryFileTransfer(comic, (token) async {
      try {
        final meta = await _client.writeFromFile(
          localPath,
          encodedPath,
          headers: headers,
          onProgress: onProgress,
          cancelToken: token,
        );
        return RemoteTransferMetadata(eTag: meta.eTag, mTime: meta.mTime);
      } on DioException catch (e) {
        if (e.response?.statusCode == 412) {
          throw SyncPreconditionFailedException(remotePath, e);
        }
        rethrow;
      }
    }, cancelToken);
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final comic = SyncClientBase.isComicTransfer(remotePath, localPath);
    return _retryFileTransfer(comic, (token) async {
      final meta = await _client.read2File(
        _safeEncodePath(remotePath),
        localPath,
        onProgress: onProgress,
        cancelToken: token,
      );
      return RemoteTransferMetadata(eTag: meta.eTag, mTime: meta.mTime);
    });
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    try {
      return await readDir(path);
    } catch (e) {
      if (e is DioException && e.response?.statusCode == 404) {
        await mkdirAll(path);
        return [];
      }
      rethrow;
    }
  }

  @override
  String get protocolName => 'WebDAV';

  @override
  Map<String, dynamic> get config => Map.from(_config);

  @override
  void updateConfig(Map<String, dynamic> newConfig) {
    _config.addAll(newConfig);
    _ensuredDirs.clear();
    _initClient();
  }

  @override
  bool get isConfigured {
    return _config.containsKey('url') &&
        _config.containsKey('username') &&
        _config.containsKey('password') &&
        _config['url']?.isNotEmpty == true &&
        _config['username']?.isNotEmpty == true &&
        _config['password']?.isNotEmpty == true;
  }

  String _safeEncodePath(String path) {
    return Uri.encodeComponent(path).replaceAll('%2F', '/');
  }
}
