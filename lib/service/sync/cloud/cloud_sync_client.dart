import 'dart:async';
import 'library_workspace.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:path/path.dart' as p;

part 'cloud_blob_upload.dart';

/// Thrown when the cloud server rejects a device token (401/403) because the
/// device was revoked or credentials are no longer valid.
class CloudAuthRevokedException implements Exception {
  const CloudAuthRevokedException([this.message = 'Device token revoked']);

  final String message;

  @override
  String toString() => 'CloudAuthRevokedException: $message';
}

/// Short-lived WebView credential. Never pass it to a URL, script or log.
final class NativeVisitCookie {
  const NativeVisitCookie._(this.value, this.secure);

  static const name = 'anx_session';
  static const lifetime = 7200;
  final String value;
  final bool secure;
  int get expiresIn => lifetime;
}

/// Distinguish an unavailable remote file from a missing local destination.
class CloudFileMissing extends PathNotFoundException {
  const CloudFileMissing() : super('', const OSError('Remote file not found'));
}

/// A peer changed a deletion after the reader reviewed it.
class CloudDeletionChanged implements Exception {
  const CloudDeletionChanged();
}

/// A remote clear won the race with a vector upload.
class CloudVectorCleared implements Exception {
  const CloudVectorCleared();
}

class CloudLoginResult {
  const CloudLoginResult({
    required this.baseUrl,
    required this.deviceId,
    required this.token,
    required this.generation,
    required this.libraryId,
  });

  final String baseUrl;
  final String deviceId;
  final String token;
  final String generation;
  final String libraryId;
  Map<String, dynamic> get config => {
        'url': baseUrl,
        'deviceId': deviceId,
        'token': token,
        'libraryId': libraryId,
        'generation': generation,
      };
}

class CloudHealthInfo {
  const CloudHealthInfo({
    required this.status,
    required this.version,
    required this.configured,
    required this.libraryId,
  });

  final String status;
  final String version;
  final bool configured;
  final String libraryId;
}

class CloudSyncStatus {
  const CloudSyncStatus({
    required this.libraryId,
    required this.latestSeq,
    required this.serverTimeMs,
    required this.protocolVersion,
  });

  final String libraryId;
  final int latestSeq;
  final int serverTimeMs;
  final int protocolVersion;
}

class CloudBookBlobInfo {
  const CloudBookBlobInfo({
    required this.bookKey,
    this.fileSha256,
    this.coverSha256,
    this.fileSizeBytes,
    this.format,
  });

  final String bookKey;
  final String? fileSha256;
  final String? coverSha256;
  final int? fileSizeBytes;
  final String? format;

  bool get hasFile => fileSha256 != null && fileSha256!.isNotEmpty;
  bool get hasCover => coverSha256 != null && coverSha256!.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'bookKey': bookKey,
        if (fileSha256 != null && fileSha256!.isNotEmpty)
          'fileSha256': fileSha256,
        if (coverSha256 != null && coverSha256!.isNotEmpty)
          'coverSha256': coverSha256,
        if (fileSizeBytes != null) 'fileSizeBytes': fileSizeBytes,
        if (format != null && format!.isNotEmpty) 'format': format,
      };

  factory CloudBookBlobInfo.fromJson(Map<String, dynamic> json) =>
      CloudBookBlobInfo(
        bookKey: json['bookKey']?.toString() ?? '',
        fileSha256: json['fileSha256']?.toString(),
        coverSha256: json['coverSha256']?.toString(),
        fileSizeBytes: (json['fileSizeBytes'] as num?)?.toInt(),
        format: json['format']?.toString(),
      );
}

class CloudBookListEntry {
  const CloudBookListEntry({
    required this.record,
    required this.blob,
    required this.serverSeq,
  });

  final SyncBookRecord record;
  final CloudBookBlobInfo blob;
  final int serverSeq;
}

class CloudPullResponse {
  const CloudPullResponse({
    required this.libraryId,
    required this.since,
    required this.nextSeq,
    required this.latestSeq,
    required this.hasMore,
    required this.books,
    required this.bookBlobs,
    required this.notes,
    required this.groups,
    required this.tags,
    required this.bookTags,
    required this.themes,
    required this.readingTimeCounters,
    required this.readingTimeCleared,
  });

  final String libraryId;
  final int since;
  final int nextSeq;
  final int latestSeq;
  final bool hasMore;
  final List<SyncBookRecord> books;
  final Map<String, CloudBookBlobInfo> bookBlobs;
  final List<SyncNoteRecord> notes;
  final List<SyncGroupRecord> groups;
  final List<SyncTagRecord> tags;
  final List<SyncBookTagRecord> bookTags;
  final List<SyncThemeRecord> themes;
  final List<ReadingTimeCounterRecord> readingTimeCounters;
  final List<ReadingTimeClearedRecord> readingTimeCleared;

  bool get isEmpty =>
      books.isEmpty &&
      notes.isEmpty &&
      groups.isEmpty &&
      tags.isEmpty &&
      bookTags.isEmpty &&
      themes.isEmpty &&
      readingTimeCounters.isEmpty &&
      readingTimeCleared.isEmpty;
}

class CloudPushRequest {
  const CloudPushRequest({
    required this.idempotencyKey,
    this.books = const [],
    this.bookFileSha256s = const {},
    this.bookCoverSha256s = const {},
    this.baseProgress = const {},
    this.baseDelete = const {},
    this.reimportAfter = const {},
    this.notes = const [],
    this.groups = const [],
    this.newGroups = const {},
    this.groupBases = const {},
    this.targetCreated = const {},
    this.replacedMembers = const {},
    this.tags = const [],
    this.bookTags = const [],
    this.themes = const [],
    this.readingTimeCounters = const [],
    this.readingTimeCleared = const [],
  });

  final String idempotencyKey;
  final List<SyncBookRecord> books;
  final Map<String, String> bookFileSha256s;
  final Map<String, String> bookCoverSha256s;
  final Map<String, HlcTimestamp> baseProgress;
  final Map<String, HlcTimestamp> baseDelete;
  final Map<String, HlcTimestamp> reimportAfter;
  final List<SyncNoteRecord> notes;
  final List<SyncGroupRecord> groups;
  final Set<String> newGroups;
  // A null base means a locally abandoned folder was never acknowledged.
  final Map<String, SyncGroupRecord?> groupBases;
  final Map<String, String> targetCreated;
  final Map<String, List<String>> replacedMembers;
  final List<SyncTagRecord> tags;
  final List<SyncBookTagRecord> bookTags;
  final List<SyncThemeRecord> themes;
  final List<ReadingTimeCounterRecord> readingTimeCounters;
  final List<ReadingTimeClearedRecord> readingTimeCleared;

  bool get isEmpty =>
      books.isEmpty &&
      notes.isEmpty &&
      groups.isEmpty &&
      tags.isEmpty &&
      bookTags.isEmpty &&
      themes.isEmpty &&
      readingTimeCounters.isEmpty &&
      readingTimeCleared.isEmpty;

  Map<String, dynamic> toJson() => {
        'idempotencyKey': idempotencyKey,
        if (books.isNotEmpty)
          'books': [
            for (final b in books)
              {
                ...b.toJson(),
                if (targetCreated[b.bookKey] case final created?)
                  'groupCreateTimeIso': created,
                // A local offline row may predate UTC storage. Convert on its
                // originating device, never when reading a remote snapshot.
                if (DateTime.tryParse(b.progressUpdateTimeIso) case final time?)
                  'progressUpdateTimeIso': time.toUtc().toIso8601String(),
                if (baseDelete[b.bookKey] case final stamp?)
                  'baseDeleteHlc': stamp.encode(),
                if (reimportAfter[b.bookKey] case final stamp?)
                  'reimportAfter': stamp.encode(),
                if (baseProgress[b.bookKey] case final stamp?)
                  'baseProgressHlc': stamp.encode(),
                if (bookFileSha256s[b.bookKey] case final sha?)
                  'fileSha256': sha,
                if (bookCoverSha256s[b.bookKey] case final sha?)
                  'coverSha256': sha,
              }
          ],
        if (notes.isNotEmpty) 'notes': [for (final n in notes) n.toJson()],
        if (groups.isNotEmpty)
          'groups': [
            for (final g in groups)
              {
                ...g.toJson(),
                if (newGroups.contains(g.groupKey)) 'newGroup': true,
                if (replacedMembers[g.groupKey] case final members?)
                  'baseGroupMembers': members,
                if (groupBases.containsKey(g.groupKey)) ...{
                  'baseGroupHlc': groupBases[g.groupKey]?.hlc.encode(),
                  'baseShelf': groupBases[g.groupKey]?.shelf,
                  'baseGroupCreated': groupBases[g.groupKey]?.createTimeIso,
                },
              },
          ],
        if (tags.isNotEmpty) 'tags': [for (final t in tags) t.toJson()],
        if (bookTags.isNotEmpty)
          'bookTags': [for (final bt in bookTags) bt.toJson()],
        if (themes.isNotEmpty) 'themes': [for (final th in themes) th.toJson()],
        if (readingTimeCounters.isNotEmpty)
          'readingTimeCounters': [
            for (final rt in readingTimeCounters) rt.toJson()
          ],
        if (readingTimeCleared.isNotEmpty)
          'readingTimeCleared': [
            for (final c in readingTimeCleared) c.toJson()
          ],
      };
}

class CloudPushResponse {
  const CloudPushResponse({
    required this.prevSeq,
    required this.appliedSeq,
    required this.libraryId,
    required this.changedBooks,
    required this.changedNotes,
    required this.changedOthers,
    required this.mergedBooks,
    required this.mergedNotes,
    this.retainedGroups = const [],
  });

  final int prevSeq;
  final int appliedSeq;
  final String libraryId;
  final int changedBooks;
  final int changedNotes;
  final int changedOthers;
  final List<SyncBookRecord> mergedBooks;
  final List<SyncNoteRecord> mergedNotes;
  final List<SyncGroupRecord> retainedGroups;
}

class BlobCheckResult {
  const BlobCheckResult({
    required this.presentSha256s,
    required this.md5ToSha256,
  });

  final Set<String> presentSha256s;
  final Map<String, String> md5ToSha256;
}

class CloudAssetInfo {
  const CloudAssetInfo({
    required this.name,
    required this.sha256,
    required this.sizeBytes,
    required this.mimeType,
  });

  final String name;
  final String sha256;
  final int sizeBytes;
  final String mimeType;
}

typedef CloudProgress = ({
  String key,
  String position,
  double percentage,
  String updated,
  String? lastReadAtIso,
  HlcTimestamp clock,
});

typedef ProgressExchange = ({
  int seq,
  bool pushed,
  List<CloudProgress> progress,
});

class CloudSseEvent {
  const CloudSseEvent({
    required this.seq,
    required this.sourceDevice,
    required this.sourceName,
    required this.changes,
    required this.timestampMs,
  });

  final int seq;
  final String sourceDevice;
  final String sourceName;
  final List<Map<String, dynamic>> changes;
  final int timestampMs;
}

/// Manages a reconnecting Server-Sent Events connection to `/api/events`.
class CloudSseSubscription {
  CloudSseSubscription._({
    required this.client,
    required this.onEvent,
    this.onAuthRevoked,
    required int initialSeq,
  }) : _lastSeq = initialSeq;

  final CloudSyncClient client;
  final void Function(CloudSseEvent event) onEvent;
  final void Function()? onAuthRevoked;

  // This is the last *applied* cursor. Receiving an SSE frame, even a
  // complete one, does not mean the pull or local transaction succeeded.
  int _lastSeq;
  int _seenSeq = 0;
  bool _reconnecting = false;
  bool _closed = false;
  HttpClient? _httpClient;
  Timer? _reconnectTimer;
  int _backoffIndex = 0;

  static const _backoffsSec = [1, 2, 5, 10, 30];

  void updateCursor(int seq) {
    if (seq > _lastSeq) _lastSeq = seq;
  }

  void _start() {
    if (_closed) return;
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (_closed) return;
    _httpClient?.close(force: true);
    final httpClient = client._createIoHttpClient();
    _httpClient = httpClient;
    try {
      final uri = Uri.parse(
          '${client.baseUrl}/api/events?since=$_lastSeq&excludeSelf=1');
      final req =
          await httpClient.getUrl(uri).timeout(const Duration(seconds: 15));
      req.headers.set('Authorization', 'Bearer ${client.token}');
      req.followRedirects = false;
      req.headers.set('X-Anx-Library', client.libraryId);
      req.headers.set('X-Anx-Generation', client.generation);
      req.headers.set('Accept', 'text/event-stream');
      req.headers.set('Cache-Control', 'no-cache');
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (_closed) {
        httpClient.close(force: true);
        return;
      }
      if (res.statusCode == 401 ||
          res.statusCode == 403 ||
          res.statusCode == 409) {
        _closed = true;
        httpClient.close(force: true);
        onAuthRevoked?.call();
        return;
      }
      if (res.statusCode != 200) {
        httpClient.close(force: true);
        _scheduleReconnect();
        return;
      }
      _backoffIndex = 0;
      _seenSeq = _lastSeq;

      String? currentEvent;
      final dataLines = <String>[];
      await for (final line
          in res.transform(utf8.decoder).transform(const LineSplitter())) {
        if (_closed) break;
        if (line.isEmpty) {
          if (dataLines.isNotEmpty) {
            final payload = dataLines.join('\n');
            _handleFrame(currentEvent ?? 'message', payload);
          }
          currentEvent = null;
          dataLines.clear();
          continue;
        }
        if (line.startsWith(':')) continue;
        if (line.startsWith('event:')) {
          currentEvent = line.substring(6).trim();
        } else if (line.startsWith('data:')) {
          dataLines.add(line.substring(5).trimLeft());
        }
      }
    } catch (_) {
      // Transient drop; reconnect with backoff below.
    } finally {
      if (identical(_httpClient, httpClient)) {
        httpClient.close(force: true);
        _httpClient = null;
      }
    }
    if (!_closed) _scheduleReconnect();
  }

  void _handleFrame(String eventName, String payload) {
    if (eventName != 'ready' &&
        eventName != 'sync' &&
        eventName != 'change' &&
        eventName != 'message') {
      return;
    }
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return;
      final map = decoded.map((k, v) => MapEntry(k.toString(), v));
      final seq = (map['seq'] as num?)?.toInt() ?? 0;
      if (eventName == 'ready') {
        final latest = (map['latestSeq'] as num?)?.toInt();
        // Reconcile on reconnect even when there were no remote writes.
        // This is also the retry signal for a local offline edit. Replay
        // is capped by the server, so a long gap needs a pull in all cases.
        if (latest != null && (_reconnecting || latest - _lastSeq > 100)) {
          onEvent(CloudSseEvent(
              seq: latest,
              sourceDevice: '',
              sourceName: '',
              changes: const [],
              timestampMs: 0));
        }
        return;
      }
      if (seq <= _lastSeq || seq <= _seenSeq) return;
      _seenSeq = seq;
      final sourceDevice = map['sourceDevice']?.toString() ?? '';
      if (sourceDevice == client.deviceId) return;
      final rawChanges = map['changes'] as List? ?? const [];
      final changes = <Map<String, dynamic>>[
        for (final c in rawChanges)
          if (c is Map) c.map((k, v) => MapEntry(k.toString(), v)),
      ];
      onEvent(CloudSseEvent(
        seq: seq,
        sourceDevice: sourceDevice,
        sourceName: map['sourceName']?.toString() ?? sourceDevice,
        changes: changes,
        timestampMs: (map['timestampMs'] as num?)?.toInt() ?? 0,
      ));
    } catch (_) {}
  }

  void _scheduleReconnect() {
    if (_closed) return;
    _reconnecting = true;
    _reconnectTimer?.cancel();
    final delaySec =
        _backoffsSec[_backoffIndex.clamp(0, _backoffsSec.length - 1)];
    if (_backoffIndex < _backoffsSec.length - 1) _backoffIndex++;
    _reconnectTimer = Timer(Duration(seconds: delaySec), _connect);
  }

  void close() {
    _closed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _httpClient?.close(force: true);
    _httpClient = null;
  }
}

/// HTTP & SSE client for the self-hosted Anx Cloud server.
class CloudSyncClient {
  CloudSyncClient({
    required String baseUrl,
    required this.token,
    required this.deviceId,
    this.libraryId = '',
    this.generation = '',
    this.isCurrent,
    bool useCertificateTrust = true,
  })  : baseUrl = normalizeBaseUrl(baseUrl),
        _useCertificateTrust = useCertificateTrust {
    _dio = _buildDio(
      baseUrl: this.baseUrl,
      token: token,
      useCertificateTrust: _useCertificateTrust,
      onBytesSent: (n) => _bytesSent += n,
      onBytesReceived: (n) => _bytesReceived += n,
      onRequest: () => _requestCount++,
    );
    _dio.options.headers['X-Anx-Library'] = libraryId;
    _dio.options.headers['X-Anx-Generation'] = generation;
  }

  final String baseUrl;
  final String token;
  final String deviceId;
  final String libraryId;
  final String generation;
  final bool Function()? isCurrent;
  final bool _useCertificateTrust;
  late final Dio _dio;
  final _uploadSlots = _BlobUploadSlots();

  int _requestCount = 0;
  int _bytesSent = 0;
  int _bytesReceived = 0;

  int get requestCount => _requestCount;
  int get bytesSent => _bytesSent;
  int get bytesReceived => _bytesReceived;
  int get totalBytes => _bytesSent + _bytesReceived;

  void resetTrafficMetrics() {
    _requestCount = 0;
    _bytesSent = 0;
    _bytesReceived = 0;
  }

  String get protocolName => 'Anx Cloud';

  bool get isConfigured => baseUrl.isNotEmpty && token.isNotEmpty;

  Map<String, dynamic> get config => {
        'url': baseUrl,
        'deviceId': deviceId,
        'token': token,
        'libraryId': libraryId,
        'generation': generation,
      };

  static String normalizeBaseUrl(String raw) {
    var trimmed = raw.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static bool isValidServerUrl(String raw) {
    final uri = Uri.tryParse(normalizeBaseUrl(raw));
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    return scheme == 'https' || scheme == 'http';
  }

  /// The companion site and API share an origin. Only the local test
  /// fixture may use HTTP. Do not send a password to a prefix that the
  /// web reader would silently strip when opening /api.
  static bool isOnlineServerUrl(String raw) {
    if (!isValidServerUrl(raw)) return false;
    final uri = Uri.parse(normalizeBaseUrl(raw));
    return uri.path.isEmpty &&
        (uri.scheme == 'https' ||
            uri.host == 'localhost' ||
            InternetAddress.tryParse(uri.host)?.isLoopback == true);
  }

  /// Stable scope hash identifying one Anx Cloud library destination.
  static String? computeAccountScope(Map<String, dynamic> config) =>
      LibraryWorkspace.identity(config);

  static bool isComicTransfer(String path, [String? otherPath]) {
    bool isCbz(String? value) =>
        value != null && value.trim().toLowerCase().endsWith('.cbz');
    return isCbz(path) || isCbz(otherPath);
  }

  HttpClient _createIoHttpClient() {
    if (_useCertificateTrust) {
      try {
        return CertificateTrustService.createClient('anx-cloud');
      } catch (_) {
        // Fallback for unit tests where Prefs is not initialized.
      }
    }
    return HttpClient();
  }

  static Dio _buildDio({
    required String baseUrl,
    String? token,
    required bool useCertificateTrust,
    void Function(int)? onBytesSent,
    void Function(int)? onBytesReceived,
    void Function()? onRequest,
  }) {
    final dio = Dio(BaseOptions(
      baseUrl: baseUrl,
      followRedirects: false,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 60),
      sendTimeout: const Duration(seconds: 60),
      headers: {
        if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      },
      validateStatus: (status) => status != null && status < 500,
    ));
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        if (useCertificateTrust) {
          try {
            return CertificateTrustService.createClient('anx-cloud');
          } catch (_) {}
        }
        return HttpClient();
      },
    );
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        onRequest?.call();
        final data = options.data;
        if (data is String) {
          onBytesSent?.call(utf8.encode(data).length);
        } else if (data is Map || data is List) {
          onBytesSent?.call(utf8.encode(jsonEncode(data)).length);
        } else if (data is List<int>) {
          onBytesSent?.call(data.length);
        }
        handler.next(options);
      },
      onResponse: (response, handler) {
        final data = response.data;
        if (data is String) {
          onBytesReceived?.call(utf8.encode(data).length);
        } else if (data is Map || data is List) {
          onBytesReceived?.call(utf8.encode(jsonEncode(data)).length);
        } else if (data is List<int>) {
          onBytesReceived?.call(data.length);
        }
        handler.next(response);
      },
    ));
    return dio;
  }

  void _checkCurrent() {
    if (isCurrent != null && !isCurrent!()) {
      throw StateError('Anx Cloud session changed');
    }
  }

  Map<String, dynamic> _expectJsonMap(Response<dynamic> response) {
    // A reply may have been fully buffered just before consent was withdrawn.
    _checkCurrent();
    final status = response.statusCode ?? 0;
    if (status == 409 &&
        response.data is Map &&
        response.data['error'] == 'library_changed') {
      throw const CloudAuthRevokedException('Cloud library changed');
    }
    if (status == 401 || status == 403) {
      throw CloudAuthRevokedException(
        _extractErrorMessage(response.data) ?? 'Unauthorized ($status)',
      );
    }
    if (status < 200 || status >= 300) {
      throw DioException(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
        error: _extractErrorMessage(response.data) ?? 'HTTP $status',
      );
    }
    final data = response.data;
    if (data is Map<String, dynamic>) return data;
    if (data is Map) {
      return data.map((k, v) => MapEntry(k.toString(), v));
    }
    if (data is String && data.isNotEmpty) {
      final decoded = jsonDecode(data);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    }
    throw const FormatException('Expected JSON object from Anx Cloud server');
  }

  static String? _extractErrorMessage(dynamic data) {
    if (data is Map) {
      return data['message']?.toString() ?? data['error']?.toString();
    }
    return null;
  }

  // ---- Static Unauthenticated Helpers ----

  static Future<CloudHealthInfo> checkHealth(
    String url, {
    bool useCertificateTrust = true,
  }) async {
    final norm = normalizeBaseUrl(url);
    if (!isValidServerUrl(norm)) {
      throw const FormatException('Invalid Anx Cloud server URL');
    }
    final dio = _buildDio(
      baseUrl: norm,
      useCertificateTrust: useCertificateTrust,
    );
    try {
      final res = await dio.get<dynamic>('/api/health');
      if (res.statusCode != 200 || res.data is! Map) {
        throw DioException(
          requestOptions: res.requestOptions,
          response: res,
          type: DioExceptionType.badResponse,
        );
      }
      final map = (res.data as Map).map((k, v) => MapEntry(k.toString(), v));
      return CloudHealthInfo(
        status: map['status']?.toString() ?? '',
        version: map['version']?.toString() ?? '',
        configured: map['configured'] == true,
        libraryId: map['libraryId']?.toString() ?? '',
      );
    } finally {
      dio.close();
    }
  }

  /// Preview is authenticated but never issues a device token.
  static Future<Map<String, dynamic>> previewLibrary({
    bool copyCatalog = false,
    required String url,
    required String password,
    bool useCertificateTrust = true,
  }) async {
    if (!isValidServerUrl(url))
      throw const FormatException('Invalid cloud URL');
    final dio = _buildDio(
        baseUrl: normalizeBaseUrl(url),
        useCertificateTrust: useCertificateTrust);
    try {
      final result = await dio.post<dynamic>('/api/auth/login', data: {
        'password': password,
        'mode': 'preview',
        if (copyCatalog) 'copyCatalog': true
      });
      if (result.statusCode != 200 || result.data is! Map) {
        throw const CloudAuthRevokedException();
      }
      final data = Map<String, dynamic>.from(result.data as Map);
      if (LibraryWorkspace.identity({...data, 'url': url}) == null ||
          data['bookCount'] is! int ||
          data['fileBytes'] is! int ||
          data['sampleTitles'] is! List) {
        throw const FormatException('Invalid cloud preview');
      }
      return data;
    } finally {
      dio.close();
    }
  }

  static Future<CloudLoginResult> loginDevice({
    Map<String, dynamic>? preview,
    required String url,
    required String password,
    String? deviceId,
    required String deviceName,
    required String platform,
    bool useCertificateTrust = true,
  }) async {
    final norm = normalizeBaseUrl(url);
    if (!isValidServerUrl(norm)) {
      throw const FormatException('Invalid Anx Cloud server URL');
    }
    final dio = _buildDio(
      baseUrl: norm,
      useCertificateTrust: useCertificateTrust,
    );
    try {
      final res = await dio.post<dynamic>(
        '/api/auth/login',
        data: {
          'mode': 'device',
          if (preview != null) ...{
            'libraryId': preview['libraryId'],
            'generation': preview['generation'],
          },
          'password': password,
          if (deviceId != null && deviceId.trim().isNotEmpty)
            'deviceId': deviceId.trim(),
          'deviceName': deviceName,
          'platform': platform,
        },
      );
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw CloudAuthRevokedException(
          _extractErrorMessage(res.data) ?? 'Invalid password',
        );
      }
      if (res.statusCode != 200 || res.data is! Map) {
        throw DioException(
          requestOptions: res.requestOptions,
          response: res,
          type: DioExceptionType.badResponse,
          error: _extractErrorMessage(res.data) ?? 'HTTP ${res.statusCode}',
        );
      }
      final map = (res.data as Map).map((k, v) => MapEntry(k.toString(), v));
      final token = map['token']?.toString() ?? '';
      final issuedId = map['deviceId']?.toString() ?? '';
      final libId = map['libraryId']?.toString() ?? '';
      final generation = map['generation']?.toString() ?? '';
      if (token.isEmpty ||
          issuedId.isEmpty ||
          libId.isEmpty ||
          generation.isEmpty ||
          preview != null &&
              (libId != preview['libraryId'] ||
                  generation != preview['generation'])) {
        throw const FormatException('Server did not issue a device token');
      }
      return CloudLoginResult(
        baseUrl: norm,
        deviceId: issuedId,
        token: token,
        libraryId: libId,
        generation: generation,
      );
    } finally {
      dio.close();
    }
  }

  // ---- Auth & Devices ----

  Future<void> logout() async {
    final res = await _dio.post<dynamic>('/api/auth/logout',
        options: Options(followRedirects: false, validateStatus: (_) => true));
    if (res.statusCode != 200 || res.data is! Map || res.data['ok'] != true) {
      throw const FormatException('Device sign-out was not confirmed');
    }
  }

  Future<void> ping() async {
    await status();
  }

  Future<Map<String, dynamic>> me({CancelToken? cancelToken}) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/auth/me',
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        validateStatus: (_) => true,
        headers: const {'Cache-Control': 'no-cache'},
      ),
    );
    return _identityResponse(res);
  }

  /// Only the native client can exchange its device login for a WebView visit.
  /// Do not follow a redirect, reuse a browser cookie, or forward browser headers.
  Future<NativeVisitCookie> nativeVisit({CancelToken? cancelToken}) async {
    _checkCurrent();
    final uri = Uri.parse(baseUrl);
    if (!isOnlineServerUrl(baseUrl) ||
        [token, deviceId, libraryId, generation].any((s) => s.trim().isEmpty)) {
      throw const FormatException('Invalid native visit destination');
    }
    final res = await _dio.post<dynamic>(
      '/api/auth/native-visit',
      cancelToken: cancelToken,
      options: Options(
        followRedirects: false,
        responseType: ResponseType.stream,
        validateStatus: (_) => true,
        headers: {'Cache-Control': 'no-cache', 'X-Anx-Device': deviceId},
      ),
    );
    final data = await _identityResponse(res);
    _checkCurrent();
    if (data['deviceId'] != deviceId ||
        data['libraryId'] != libraryId ||
        data['generation'] != generation) {
      throw const CloudAuthRevokedException('Native visit identity changed');
    }
    final header = res.headers[HttpHeaders.setCookieHeader]?.singleOrNull;
    final parts = header?.split(';') ?? const <String>[];
    final match = RegExp(r'^anx_session=(anx_web_[A-Za-z0-9_-]{43})$')
        .firstMatch(parts.firstOrNull?.trim() ?? '');
    final flags = parts.skip(1).map((s) => s.trim().toLowerCase()).toList();
    final secure = flags.contains('secure');
    final required = {
      'path=/',
      'httponly',
      'samesite=strict',
      'max-age=${NativeVisitCookie.lifetime}',
      if (secure) 'secure',
    };
    if (match == null ||
        uri.scheme == 'https' && !secure ||
        data['expiresIn'] is! int ||
        data['expiresIn'] != NativeVisitCookie.lifetime ||
        flags.length != required.length ||
        !flags.toSet().containsAll(required)) {
      throw const FormatException('Invalid native visit cookie');
    }
    return NativeVisitCookie._(match.group(1)!, secure);
  }

  // A login page from a captive portal or reverse proxy must never unlock
  // the reader. Bound the decoded body even for chunked or compressed replies.
  Future<Map<String, dynamic>> _identityResponse(Response<dynamic> res) async {
    final body = res.data as ResponseBody;
    final mime = res.headers[Headers.contentTypeHeader]?.singleOrNull
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    if ((res.statusCode != 200 && res.statusCode != 409) ||
        mime != 'application/json') {
      await body.stream.listen(null).cancel();
      _checkCurrent();
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw const CloudAuthRevokedException();
      }
      throw const FormatException('Invalid cloud identity response');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body.stream) {
      if (bytes.length + chunk.length > 64 * 1024) {
        throw const FormatException('Cloud identity response is too large');
      }
      bytes.add(chunk);
    }
    try {
      res.data = jsonDecode(utf8.decode(bytes.takeBytes()));
    } on FormatException {
      // The decoder's default exception includes a snippet of the response.
      throw const FormatException('Invalid cloud identity response');
    }
    if (res.data is! Map) {
      throw const FormatException('Expected cloud identity object');
    }
    if (res.statusCode == 409 && res.data['error'] == 'device_changed') {
      throw const CloudAuthRevokedException('Cloud device changed');
    }
    return _expectJsonMap(res);
  }

  Future<CloudSyncStatus> status() async {
    _checkCurrent();
    final res = await _dio.get<dynamic>('/api/sync/status');
    final map = _expectJsonMap(res);
    return CloudSyncStatus(
      libraryId: map['libraryId']?.toString() ?? '',
      latestSeq: (map['latestSeq'] as num?)?.toInt() ?? 0,
      serverTimeMs: (map['serverTimeMs'] as num?)?.toInt() ?? 0,
      protocolVersion: (map['protocolVersion'] as num?)?.toInt() ?? 1,
    );
  }

  Future<List<SyncKnownDeviceInfo>> listDevices() async {
    _checkCurrent();
    final res = await _dio.get<dynamic>('/api/devices');
    final map = _expectJsonMap(res);
    final currentId = map['currentDeviceId']?.toString() ?? deviceId;
    final rawList = map['devices'] as List? ?? const [];
    return [
      for (final item in rawList)
        if (item is Map)
          SyncKnownDeviceInfo(
            deviceId: item['deviceId']?.toString() ?? '',
            deviceName: item['deviceName']?.toString() ?? '',
            platform: item['platform']?.toString() ?? 'unknown',
            lastSeenIso: item['lastSeenMs'] is num
                ? DateTime.fromMillisecondsSinceEpoch(
                    (item['lastSeenMs'] as num).toInt(),
                  ).toIso8601String()
                : '',
            revoked: item['revoked'] == true,
            isCurrent: item['deviceId']?.toString() == currentId,
          ),
    ];
  }

  Future<void> renameDevice(String targetDeviceId, String newName) async {
    _checkCurrent();
    final encoded = Uri.encodeComponent(targetDeviceId);
    final res = await _dio.patch<dynamic>(
      '/api/devices/$encoded',
      data: {'deviceName': newName},
    );
    _expectJsonMap(res);
  }

  Future<void> revokeDevice(String targetDeviceId) async {
    _checkCurrent();
    final encoded = Uri.encodeComponent(targetDeviceId);
    final res = await _dio.delete<dynamic>('/api/devices/$encoded');
    _expectJsonMap(res);
  }

  // ---- Incremental Core Sync ----

  Future<ProgressExchange?> exchangeProgress({
    required int since,
    SyncBookRecord? update,
    HlcTimestamp? base,
    SyncBookRecord? visit,
  }) async {
    _checkCurrent();
    final response = await _dio.post<dynamic>('/api/sync/progress', data: {
      'since': since,
      if (visit != null) ...{
        'visitBookKey': visit.bookKey,
        'visitAt': visit.lastReadAtIso,
      },
      if (update != null) ...{
        'bookKey': update.bookKey,
        'base': base!.encode(),
        'lastReadPosition': update.lastReadPosition,
        'readingPercentage': update.readingPercentage,
        'progressUpdateTimeIso': DateTime.parse(update.progressUpdateTimeIso)
            .toUtc()
            .toIso8601String(),
        // A turn back to the same locator or a rejected stale page still
        // represents a real visit, even when both times happen to match.
        if (update.lastReadAtIso != null) 'lastReadAtIso': update.lastReadAtIso,
      },
    });
    _checkCurrent();
    // Servers predating compact progress only implement push/pull.
    if (response.statusCode == 404 || response.statusCode == 405) return null;
    final map = _expectJsonMap(response);
    if (map['retry'] == true) return null;
    if (map['libraryId'] != libraryId ||
        map['seq'] is! int ||
        map['seq'] < since ||
        map['pushed'] is! bool ||
        map['progress'] is! List) {
      throw const FormatException('Invalid cloud progress response');
    }
    final progress = <CloudProgress>[];
    for (final item in map['progress'] as List) {
      final clock = HlcTimestamp.parse(item['progressHlc'] as String);
      final pct = (item['readingPercentage'] as num).toDouble();
      if (clock.isZero || !pct.isFinite || pct < 0 || pct > 1) {
        throw const FormatException('Invalid cloud progress');
      }
      progress.add((
        key: item['bookKey'] as String,
        position: item['lastReadPosition'] as String,
        percentage: pct,
        updated: item['progressUpdateTimeIso'] as String,
        lastReadAtIso: item['lastReadAtIso'] as String?,
        clock: clock,
      ));
    }
    if (visit != null &&
        !progress
            .any((p) => p.key == visit.bookKey && p.lastReadAtIso != null)) {
      return null; // Legacy server ignored the visit. Reconcile via a snapshot.
    }
    if ((update != null && !progress.any((p) => p.key == update.bookKey)) ||
        (map['seq'] > since && progress.isEmpty)) {
      throw const FormatException('Incomplete cloud progress');
    }
    return (
      seq: map['seq'] as int,
      pushed: map['pushed'] as bool,
      progress: progress
    );
  }

  Future<CloudPullResponse> pull({required int since, int limit = 500}) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/sync/pull',
      queryParameters: {'since': since, 'limit': limit},
    );
    final map = _expectJsonMap(res);

    final books = <SyncBookRecord>[];
    final bookBlobs = <String, CloudBookBlobInfo>{};
    for (final raw in (map['books'] as List? ?? const [])) {
      if (raw is! Map) continue;
      final item = raw.map((k, v) => MapEntry(k.toString(), v));
      final rec = SyncBookRecord.fromJson(item);
      books.add(rec);
      bookBlobs[rec.bookKey] = CloudBookBlobInfo(
        bookKey: rec.bookKey,
        fileSha256: item['fileSha256']?.toString(),
        coverSha256: item['coverSha256']?.toString(),
        fileSizeBytes: (item['fileSizeBytes'] as num?)?.toInt(),
        format: item['format']?.toString(),
      );
    }

    List<T> decodeList<T>(
      dynamic raw,
      T Function(Map<String, dynamic>) fromJson,
    ) =>
        [
          for (final item in (raw as List? ?? const []))
            if (item is Map)
              fromJson(item.map((k, v) => MapEntry(k.toString(), v))),
        ];

    return CloudPullResponse(
      libraryId: map['libraryId']?.toString() ?? '',
      since: (map['since'] as num?)?.toInt() ?? since,
      nextSeq: (map['nextSeq'] as num?)?.toInt() ?? since,
      latestSeq: (map['latestSeq'] as num?)?.toInt() ?? since,
      hasMore: map['hasMore'] == true,
      books: books,
      bookBlobs: bookBlobs,
      notes: decodeList(map['notes'], SyncNoteRecord.fromJson),
      groups: decodeList(map['groups'], SyncGroupRecord.fromJson),
      tags: decodeList(map['tags'], SyncTagRecord.fromJson),
      bookTags: decodeList(map['bookTags'], SyncBookTagRecord.fromJson),
      themes: decodeList(map['themes'], SyncThemeRecord.fromJson),
      readingTimeCounters: decodeList(
        map['readingTimeCounters'],
        ReadingTimeCounterRecord.fromJson,
      ),
      readingTimeCleared: decodeList(
        map['readingTimeCleared'],
        ReadingTimeClearedRecord.fromJson,
      ),
    );
  }

  /// Copy is create-only. Never fall back to a merge on an older server.
  Future<bool> copyNewBook(CloudPushRequest request) async {
    _checkCurrent();
    final res =
        await _dio.post<dynamic>('/api/sync/copy-book', data: request.toJson());
    final status = _expectJsonMap(res)['copied'];
    if (status is! bool) throw const FormatException('Unknown copy status');
    return status;
  }

  Future<CloudPushResponse> push(CloudPushRequest request) async {
    _checkCurrent();
    final res = await _dio.post<dynamic>(
      '/api/sync/push',
      data: request.toJson(),
    );
    if (res.statusCode == 409 &&
        res.data is Map &&
        res.data['error'] == 'deletion_changed') {
      _checkCurrent();
      throw const CloudDeletionChanged();
    }
    final map = _expectJsonMap(res);
    List<T> decodeList<T>(
      dynamic raw,
      T Function(Map<String, dynamic>) fromJson,
    ) =>
        [
          for (final item in (raw as List? ?? const []))
            if (item is Map)
              fromJson(item.map((k, v) => MapEntry(k.toString(), v))),
        ];
    return CloudPushResponse(
      prevSeq: (map['prevSeq'] as num?)?.toInt() ?? -1,
      appliedSeq: (map['appliedSeq'] as num?)?.toInt() ?? 0,
      libraryId: map['libraryId']?.toString() ?? '',
      changedBooks: (map['changedBooks'] as num?)?.toInt() ?? 0,
      changedNotes: (map['changedNotes'] as num?)?.toInt() ?? 0,
      changedOthers: (map['changedOthers'] as num?)?.toInt() ?? 0,
      mergedBooks: decodeList(map['mergedBooks'], SyncBookRecord.fromJson),
      mergedNotes: decodeList(map['mergedNotes'], SyncNoteRecord.fromJson),
      retainedGroups:
          decodeList(map['retainedGroups'], SyncGroupRecord.fromJson),
    );
  }

  Future<List<CloudBookListEntry>> listBooks({
    bool includeDeleted = false,
  }) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/books',
      queryParameters: includeDeleted ? {'deleted': '1'} : null,
    );
    final map = _expectJsonMap(res);
    _checkCurrent();
    final rows = map['books'];
    if (rows is! List) throw const FormatException('Missing book list');
    final out = <CloudBookListEntry>[];
    final seen = <String>{};
    for (final item in rows) {
      if (item is! Map<String, dynamic>) {
        throw const FormatException('Invalid book list entry');
      }
      final key = item['bookKey'];
      if (key is! String || key.trim().isEmpty || !seen.add(key)) {
        throw const FormatException('Invalid or duplicate book key');
      }
      final rec = SyncBookRecord.fromJson(item);
      out.add(CloudBookListEntry(
        record: rec,
        blob: CloudBookBlobInfo(
          bookKey: rec.bookKey,
          fileSha256: item['fileSha256']?.toString(),
          coverSha256: item['coverSha256']?.toString(),
          fileSizeBytes: (item['fileSizeBytes'] as num?)?.toInt(),
          format: item['format']?.toString(),
        ),
        serverSeq: (item['serverSeq'] as num?)?.toInt() ?? 0,
      ));
    }
    return out;
  }

  // Only service-relative paths are allowed on a client that carries a device
  // credential. Cloud books supply identifiers, never request destinations.
  void _onlinePath(String path) {
    _checkCurrent();
    final uri = Uri.tryParse(path);
    if (!path.startsWith('/api/') ||
        uri == null ||
        uri.hasScheme ||
        uri.hasAuthority ||
        uri.hasFragment ||
        path.contains(r'\') ||
        uri.pathSegments.any((v) => v == '..' || v == '.')) {
      throw const FormatException('Expected an Anx API path');
    }
  }

  Future<Map<String, dynamic>> onlineJson(String method, String path,
      {Map<String, dynamic>? data, Map<String, String>? headers}) async {
    _onlinePath(path);
    if (!const {'GET', 'POST', 'PATCH', 'PUT', 'DELETE'}.contains(method) ||
        (headers?.keys.any((key) => !const {
                  'x-anx-operation',
                  'x-anx-base-seq',
                  'x-anx-delete-version',
                  'if-match',
                  'idempotency-key'
                }.contains(key.toLowerCase())) ??
            false)) {
      throw const FormatException('Invalid cloud request');
    }
    final response = await _dio.request<dynamic>(
      path,
      data: data,
      options: Options(method: method, headers: headers),
    );
    return _expectJsonMap(response);
  }

  Future<Uint8List> onlineImage(String path) async {
    _onlinePath(path);
    final result = await _dio.get<List<int>>(path,
        options: Options(responseType: ResponseType.bytes));
    _checkCurrent();
    final bytes = result.data;
    if (result.statusCode != 200) {
      // Preserve 409 book_changed versus library_changed even for a request
      // whose successful response would have been binary.
      Object? detail;
      if (bytes != null && bytes.length < 65536) {
        try {
          detail = jsonDecode(utf8.decode(bytes));
        } on FormatException {
          // A proxy error can be HTML.
        }
      }
      _expectJsonMap(Response<dynamic>(
          data: detail,
          requestOptions: result.requestOptions,
          statusCode: result.statusCode));
      throw const FormatException('Incomplete cloud image response');
    }
    if (bytes == null ||
        bytes.isEmpty ||
        result.headers.value('content-type')?.startsWith('image/') != true) {
      throw const FormatException('Invalid cloud image response');
    }
    return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  }

  /// Only read the selected asset version from this library. Cap the decoded
  /// stream too: a proxy may omit Content-Length or compress the response.
  Future<Uint8List?> onlineFont(
    String name,
    String sha256Hex,
    int sizeBytes,
  ) async {
    _checkCurrent();
    if (libraryId.isEmpty ||
        generation.isEmpty ||
        token.isEmpty ||
        name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00-\x1f]')) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sha256Hex) ||
        sizeBytes < 12 ||
        sizeBytes > 32 << 20) {
      return null;
    }
    final response = await _dio.get<ResponseBody>(
      '/api/assets/font/${Uri.encodeComponent(name)}',
      queryParameters: {'v': sha256Hex},
      options: Options(responseType: ResponseType.stream),
    );
    final body = response.data!;
    final status = response.statusCode;
    if (status == 409) {
      // Distinguish an expired library generation from a replaced asset.
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in body.stream) {
        if (bytes.length + chunk.length > 65536) return null;
        bytes.add(chunk);
      }
      final data = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (data is Map && data['error'] == 'library_changed') {
        throw const CloudAuthRevokedException('Cloud library changed');
      }
      return null;
    }
    final etag = response.headers.value(HttpHeaders.etagHeader);
    if (status != 200 || etag != null && etag != '"$sha256Hex"') {
      await body.stream.listen(null).cancel();
      if (status == 401 || status == 403) {
        throw const CloudAuthRevokedException();
      }
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    final digest = await sha256.bind(
      body.stream.map((chunk) {
        _checkCurrent();
        if (bytes.length + chunk.length > sizeBytes) {
          throw const FormatException('Cloud font exceeds declared size');
        }
        bytes.add(chunk);
        _bytesReceived += chunk.length;
        return chunk;
      }),
    ).first;
    _checkCurrent();
    return bytes.length == sizeBytes && digest.toString() == sha256Hex
        ? bytes.takeBytes()
        : null;
  }

  Future<List<SyncGroupRecord>> listGroups() async {
    _checkCurrent();
    final data = _expectJsonMap(await _dio.get<dynamic>('/api/groups'));
    final groups = data['groups'];
    if (groups is! List) throw const FormatException('Missing groups');
    return groups
        .map((e) => SyncGroupRecord.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<Map<String, dynamic>> shelfPreferences() async {
    _checkCurrent();
    final data = _expectJsonMap(
        await _dio.get<dynamic>('/api/preferences/values/shelf'));
    final values = data['values'];
    if (values is! Map<String, dynamic>) {
      throw const FormatException('Missing shelf preferences');
    }
    return values;
  }

  Future<Uint8List?> coverThumbnail(String bookKey, String coverSha256) async {
    _checkCurrent();
    if (coverSha256.isEmpty) return null;
    try {
      return await onlineImage(
          '/api/books/${Uri.encodeComponent(bookKey)}/cover'
          '?variant=thumb&v=${Uri.encodeQueryComponent(coverSha256)}');
    } on DioException catch (error) {
      if ({404, 409, 422}.contains(error.response?.statusCode)) return null;
      rethrow;
    }
  }

  // ---- Content-Addressed Blobs ----

  Future<CloudBookListEntry?> lookupBook(String key) async {
    _checkCurrent();
    final res =
        await _dio.get<dynamic>('/api/books/${Uri.encodeComponent(key)}');
    _checkCurrent();
    if (res.statusCode == 404) return null;
    final data = _expectJsonMap(res);
    final record = SyncBookRecord.fromJson(data);
    if (record.bookKey != key) throw const FormatException('Book mismatch');
    return CloudBookListEntry(
        record: record,
        blob: CloudBookBlobInfo.fromJson(data),
        serverSeq: (data['serverSeq'] as num).toInt());
  }

  Future<bool> verifyBookCopy(String key, String digest) async {
    _checkCurrent();
    final result = await _dio.post<dynamic>('/api/blobs/check',
        data: {'verifyBook': key, 'sha256': digest});
    _checkCurrent();
    return _expectJsonMap(result)['verified'] == true;
  }

  Future<BlobCheckResult> checkBlobs({
    List<String> sha256s = const [],
    List<String> md5s = const [],
  }) async {
    _checkCurrent();
    final res = await _dio.post<dynamic>(
      '/api/blobs/check',
      data: {
        if (sha256s.isNotEmpty) 'sha256s': sha256s,
        if (md5s.isNotEmpty) 'md5s': md5s,
      },
    );
    final map = _expectJsonMap(res);
    final present = {
      for (final s in (map['presentSha256s'] as List? ?? const []))
        s.toString().toLowerCase(),
    };
    final byMd5 = <String, String>{};
    if (map['md5ToSha256'] is Map) {
      for (final e in (map['md5ToSha256'] as Map).entries) {
        byMd5[e.key.toString().toLowerCase()] =
            e.value.toString().toLowerCase();
      }
    }
    return BlobCheckResult(presentSha256s: present, md5ToSha256: byMd5);
  }

  /// Import a book into this cloud library using the resumable import upload.
  /// The server's durable receipt makes a later explicit retry safe after a
  /// connection loss; this method never queues work for a background retry.
  Future<Map<String, dynamic>> importBook(
    File file, {
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    _checkCurrent();
    final length = await file.length();
    _checkCurrent();
    if (length <= 0 || length > 2 << 30) {
      throw const FormatException('Invalid cloud import size');
    }
    if (cancelToken?.cancelError case final error?) throw error;
    final digest = await sha256
        .bind(file.openRead().map((chunk) {
          _checkCurrent();
          if (cancelToken?.cancelError case final error?) throw error;
          return chunk;
        }))
        .first;
    _checkCurrent();
    if (cancelToken?.cancelError case final error?) throw error;
    final result = await _BlobUpload(
      this,
      file,
      length,
      digest.toString(),
      '',
      p.basename(file.path),
      purpose: 'import',
      onProgress: onProgress,
      cancelToken: cancelToken,
    ).run();
    final key = result['bookKey'];
    if (key is! String || key.isEmpty) {
      throw const FormatException('Invalid cloud import receipt');
    }
    return result;
  }

  Future<Map<String, dynamic>> uploadBlob({
    required String sha256Hex,
    required File file,
    required String kind,
    String? bookKey,
    String? fileName,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    _checkCurrent();
    final length = await file.length();
    _checkCurrent();
    final safeName = fileName ?? p.basename(file.path);
    if (length >= _BlobUpload.threshold) {
      return _BlobUpload(
        this,
        file,
        length,
        sha256Hex.toLowerCase(),
        kind,
        safeName,
        bookKey: bookKey,
        onProgress: onProgress,
        cancelToken: cancelToken,
      ).run();
    }
    return _uploadSlots.run(() async {
      _checkCurrent();
      final res = await _dio.put<dynamic>(
        '/api/blobs/${sha256Hex.toLowerCase()}',
        queryParameters: {
          'kind': kind,
          if (bookKey != null && bookKey.isNotEmpty) 'bookKey': bookKey,
        },
        data: file.openRead(),
        options: Options(
          headers: {
            HttpHeaders.contentLengthHeader: length,
            HttpHeaders.contentTypeHeader: 'application/octet-stream',
            'X-Filename': Uri.encodeComponent(safeName),
          },
          sendTimeout: const Duration(minutes: 10),
          receiveTimeout: const Duration(minutes: 2),
        ),
        onSendProgress: onProgress,
        cancelToken: cancelToken,
      );
      _bytesSent += length;
      return _expectJsonMap(res);
    });
  }

  /// Streams a blob to [destPath] via a temp `.part` file, verifies SHA-256,
  /// and atomically renames into place.
  Future<void> downloadBlob({
    required String sha256Hex,
    required String destPath,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final normSha = sha256Hex.trim().toLowerCase();
    await _downloadAndVerify(
      urlPath: '/api/blobs/$normSha',
      destPath: destPath,
      expectedSha256: normSha,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  Future<void> downloadBookFile({
    required String bookKey,
    required String destPath,
    String? expectedSha256,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final encoded = Uri.encodeComponent(bookKey);
    await _downloadAndVerify(
      urlPath: '/api/books/$encoded/file',
      destPath: destPath,
      expectedSha256: expectedSha256?.trim().toLowerCase(),
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  /// Stream the original for a still-current book edition to a caller-owned
  /// temporary path. A second lookup rejects replacement during the transfer.
  Future<void> downloadOriginalFile({
    required String bookKey,
    required String expectedSha256,
    required String destPath,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final expected = expectedSha256.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) {
      throw const FormatException('Invalid original version');
    }
    final before = await lookupBook(bookKey);
    if (before == null ||
        before.record.isDeleted ||
        before.blob.fileSha256 != expected) {
      throw const CloudFileMissing();
    }
    final encoded = Uri.encodeComponent(bookKey);
    await _downloadAndVerify(
      urlPath: '/api/books/$encoded/original',
      destPath: destPath,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    final after = await lookupBook(bookKey);
    if (after == null ||
        after.record.isDeleted ||
        after.blob.fileSha256 != expected) {
      final file = File(destPath);
      if (await file.exists()) await file.delete();
      throw const CloudFileMissing();
    }
  }

  Future<void> downloadCover({
    required String bookKey,
    required String destPath,
    String? coverSha256,
  }) async {
    if (coverSha256 != null && coverSha256.trim().isNotEmpty) {
      await downloadBlob(sha256Hex: coverSha256, destPath: destPath);
      return;
    }
    final encoded = Uri.encodeComponent(bookKey);
    await _downloadAndVerify(
      urlPath: '/api/books/$encoded/cover',
      destPath: destPath,
    );
  }

  Future<void> _downloadAndVerify({
    required String urlPath,
    required String destPath,
    String? expectedSha256,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    _checkCurrent();
    final destFile = File(destPath);
    await destFile.parent.create(recursive: true);
    final partPath = '$destPath.${DateTime.now().microsecondsSinceEpoch}.part';
    final partFile = File(partPath);
    try {
      final res = await _dio.download(
        urlPath,
        partPath,
        onReceiveProgress: onProgress,
        cancelToken: cancelToken,
        options: Options(
          receiveTimeout: const Duration(minutes: 10),
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      final status = res.statusCode ?? 0;
      if (status == 401 || status == 403) {
        throw CloudAuthRevokedException('Unauthorized ($status)');
      }
      if (status == 404) {
        throw const CloudFileMissing();
      }
      if (status < 200 || status >= 300) {
        throw DioException(
          requestOptions: res.requestOptions,
          response: res,
          type: DioExceptionType.badResponse,
        );
      }
      _checkCurrent();
      final size = await partFile.length();
      if (size <= 0) {
        throw const FormatException('Downloaded empty file');
      }
      _bytesReceived += size;
      if (expectedSha256 != null && expectedSha256.isNotEmpty) {
        final actual =
            (await sha256.bind(partFile.openRead()).first).toString();
        if (actual != expectedSha256) {
          throw FormatException(
            'Blob SHA-256 mismatch: expected $expectedSha256, got $actual',
          );
        }
      }
      _checkCurrent();
      await partFile.rename(destPath);
    } finally {
      if (await partFile.exists()) {
        try {
          await partFile.delete();
        } catch (_) {}
      }
    }
  }

  // ---- Optional Modules & Assets ----

  Future<Map<String, dynamic>> getAiHistory() async {
    _checkCurrent();
    final res = await _dio.get<dynamic>('/api/sync/ai-history');
    return _expectJsonMap(res);
  }

  Future<void> putAiHistory(Map<String, dynamic> bundle) async {
    _checkCurrent();
    final res = await _dio.put<dynamic>('/api/sync/ai-history', data: bundle);
    _expectJsonMap(res);
  }

  /// Called only on explicit cloud-library submissions. No local passages,
  /// OCR cache, book files, or model vectors are transferred by this lookup.
  Future<Map<String, dynamic>> searchPassages(String query,
      {int offset = 0, String? semanticModel}) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>('/api/search', queryParameters: {
      'q': query,
      'scope': 'passages',
      if (semanticModel == null)
        'exact': '1'
      else
        'semanticModel': semanticModel,
      'offset': offset,
      'limit': 20,
    });
    return _expectJsonMap(res);
  }

  Future<Map<String, dynamic>> passageModelStatus() async {
    _checkCurrent();
    return _expectJsonMap(await _dio.get<dynamic>('/api/search/semantic'));
  }

  Future<Map<String, dynamic>> getReadingData(String kind) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/sync/reading-data/${Uri.encodeComponent(kind)}',
    );
    return _expectJsonMap(res);
  }

  Future<void> putReadingData(
    String kind,
    Map<String, dynamic> payload,
  ) async {
    _checkCurrent();
    final res = await _dio.put<dynamic>(
      '/api/sync/reading-data/${Uri.encodeComponent(kind)}',
      data: payload,
    );
    _expectJsonMap(res);
  }

  Future<Map<String, dynamic>> getPreferenceGroup(String group) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/sync/preferences/${Uri.encodeComponent(group)}',
    );
    return _expectJsonMap(res);
  }

  Future<void> putPreferenceGroup(
    String group,
    Map<String, dynamic> payload,
    String hlc,
  ) async {
    _checkCurrent();
    final res = await _dio.put<dynamic>(
      '/api/sync/preferences/${Uri.encodeComponent(group)}',
      data: {'payload': payload, 'hlc': hlc},
    );
    _expectJsonMap(res);
  }

  Future<List<CloudAssetInfo>> listAssets(String kind) async {
    _checkCurrent();
    final res = await _dio.get<dynamic>(
      '/api/assets/${Uri.encodeComponent(kind)}',
    );
    final map = _expectJsonMap(res);
    return [
      for (final item in (map['items'] as List? ?? const []))
        if (item is Map)
          CloudAssetInfo(
            name: item['name']?.toString() ?? '',
            sha256: item['sha256']?.toString() ?? '',
            sizeBytes: (item['sizeBytes'] as num?)?.toInt() ?? 0,
            mimeType:
                item['mimeType']?.toString() ?? 'application/octet-stream',
          ),
    ];
  }

  Future<void> uploadAsset(String kind, String name, Uint8List bytes,
      {bool createOnly = false, String? restoreVectorMarker}) async {
    _checkCurrent();
    final res = await _dio.post<dynamic>(
      '/api/assets/${Uri.encodeComponent(kind)}',
      data: Stream<List<int>>.value(bytes),
      options: Options(
        headers: {
          HttpHeaders.contentLengthHeader: bytes.length,
          HttpHeaders.contentTypeHeader: 'application/octet-stream',
          'X-Filename': Uri.encodeComponent(name),
          if (createOnly) HttpHeaders.ifNoneMatchHeader: '*',
          if (restoreVectorMarker != null)
            'X-Anx-Vector-Restore': restoreVectorMarker,
        },
      ),
    );
    _bytesSent += bytes.length;
    if (kind == 'vector' &&
        res.statusCode == 409 &&
        res.data is Map &&
        res.data['error'] == 'vector_cleared') {
      throw const CloudVectorCleared();
    }
    _expectJsonMap(res);
  }

  Future<Uint8List?> downloadAsset(String kind, String name) async {
    _checkCurrent();
    final res = await _dio.get<List<int>>(
      '/api/assets/${Uri.encodeComponent(kind)}/${Uri.encodeComponent(name)}',
      options: Options(responseType: ResponseType.bytes),
    );
    _checkCurrent();
    final status = res.statusCode ?? 0;
    if (status == 404) return null;
    if (status == 401 || status == 403) {
      throw CloudAuthRevokedException('Unauthorized ($status)');
    }
    if (status < 200 || status >= 300) {
      throw DioException(
        requestOptions: res.requestOptions,
        response: res,
        type: DioExceptionType.badResponse,
      );
    }
    final data = res.data;
    if (data == null) return null;
    _bytesReceived += data.length;
    return Uint8List.fromList(data);
  }

  Future<void> deleteAsset(String kind, String name) async {
    _checkCurrent();
    final res = await _dio.delete<dynamic>(
      '/api/assets/${Uri.encodeComponent(kind)}/${Uri.encodeComponent(name)}',
    );
    _expectJsonMap(res);
  }

  // ---- Real-Time SSE ----

  CloudSseSubscription subscribeEvents({
    required int since,
    required void Function(CloudSseEvent event) onEvent,
    void Function()? onAuthRevoked,
  }) {
    final sub = CloudSseSubscription._(
      client: this,
      onEvent: onEvent,
      onAuthRevoked: onAuthRevoked,
      initialSeq: since,
    );
    sub._start();
    return sub;
  }

  void close() {
    _dio.close(force: true);
  }
}
