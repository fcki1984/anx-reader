import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/thought_thread.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/main.dart' show shouldSyncOnPause;
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/page/settings_page/sync.dart'
    show createLibraryBackup;
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/service/book_replacement.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/convert_to_epub/create_epub.dart';
import 'package:anx_reader/service/convert_to_epub/section.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/utils/webView/anx_headless_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:sqlite3/sqlite3.dart' as native;
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/calibre_db_bridge.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_engine.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

part 'recently_deleted_cases.dart';
part 'sync_excerpt_cases.dart';
part 'sync_thought_undo_cases.dart';
part 'sync_file_cases.dart';
part 'sync_source_cases.dart';
part 'sync_notification_cases.dart';
part 'sync_replacement_cases.dart';
part 'sync_safety_cases.dart';
part 'sync_snapshot_cases.dart';

/// In-memory WebDAV server fake simulating real-world WsgiDAV / 坚果云 quirks
/// (including `PUT` returning NO ETag and NO Last-Modified).
class _FakeSyncV2WebdavClient extends SyncClientBase {
  _FakeSyncV2WebdavClient({
    this.omitPutMetadata = true,
  });

  final bool omitPutMetadata;
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final Set<String> dirs = <String>{};
  final Map<String, String> etags = <String, String>{};
  int _rev = 0;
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

Future<Database> _openTempAnxDb(String path) async {
  sqfliteFfiInit();
  return databaseFactoryFfi.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: currentDbVersion,
      singleInstance: false,
      onCreate: (db, version) async {
        await DBHelper().onUpgradeDatabase(db, 0, version);
      },
    ),
  );
}

Future<int> _insertBookRow(
  Database db, {
  required String title,
  required String filePath,
  String coverPath = 'cover/c.png',
  String? md5,
  String position = '',
  double percentage = 0.0,
  String author = 'Author',
  double rating = 0.0,
  bool isDeleted = false,
  DateTime? updateTime,
}) async {
  final ts = (updateTime ?? DateTime(2026, 12, 8, 10, 0)).toIso8601String();
  return db.insert('tb_books', {
    'title': title,
    'cover_path': coverPath,
    'file_path': filePath,
    'last_read_position': position,
    'reading_percentage': percentage,
    'author': author,
    'is_deleted': isDeleted ? 1 : 0,
    'description': '',
    'rating': rating,
    'group_id': 0,
    'file_md5': md5,
    'create_time': ts,
    'update_time': ts,
  });
}

Future<({int statusCode, Map<String, String> headers, List<int> body})>
    _rawHttpRequest(
  String method,
  String url, {
  Map<String, String>? headers,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url));
    headers?.forEach(req.headers.set);
    final resp = await req.close();
    final bytes =
        await resp.fold<List<int>>(<int>[], (acc, b) => acc..addAll(b));
    final respHeaders = <String, String>{};
    resp.headers.forEach((k, v) => respHeaders[k.toLowerCase()] = v.join(','));
    return (
      statusCode: resp.statusCode,
      headers: respHeaders,
      body: bytes,
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EPUB Local Imported Font Loading Fix', () {
    late Directory tempRoot;
    HttpOverrides? savedHttpOverrides;

    setUp(() async {
      savedHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;

      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      tempRoot = await Directory.systemTemp.createTemp('anx_font_fix_test_');
      documentPath = tempRoot.path;
      getFontDir().createSync(recursive: true);
      await Server().start(portOverride: 0);
    });

    tearDown(() async {
      await Server().stop();
      HttpOverrides.global = savedHttpOverrides;
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test(
        'BookPlayerServer serves Chinese/spaced/percent font filenames for Origin: null (blob iframe) while still blocking external origins and invalid tokens',
        () async {
      final fontDir = getFontDir();
      final zhFont = File(p.join(fontDir.path, '霞鹜文楷 (Regular) #1.ttf'));
      final pctFont = File(p.join(fontDir.path, '100%Custom.otf'));
      await zhFont.writeAsBytes([0x00, 0x01, 0x00, 0x00, 0x11, 0x22]);
      await pctFont.writeAsBytes([0x4F, 0x54, 0x54, 0x4F, 0x33, 0x44]);

      final zhUrl = Server().fontUrl('霞鹜文楷 (Regular) #1.ttf');
      final pctUrl = Server().fontUrl('100%Custom.otf');

      // 1. Opaque `Origin: null` from sandboxed/blob EPUB iframe MUST succeed!
      final nullOriginResp = await _rawHttpRequest(
        'GET',
        zhUrl,
        headers: const {'Origin': 'null'},
      );
      expect(nullOriginResp.statusCode, equals(200));
      expect(nullOriginResp.headers['content-type'], equals('font/ttf'));
      expect(
        nullOriginResp.headers['access-control-allow-origin'],
        equals('*'),
      );
      expect(nullOriginResp.body, equals([0x00, 0x01, 0x00, 0x00, 0x11, 0x22]));

      // 2. OPTIONS preflight with `Origin: null` succeeds with 204.
      final preflight = await _rawHttpRequest(
        'OPTIONS',
        zhUrl,
        headers: const {'Origin': 'null'},
      );
      expect(preflight.statusCode, equals(204));
      expect(preflight.headers['access-control-allow-origin'], equals('*'));

      // 3. Filename with `%` is NOT double-decoded and serves font/otf.
      final pctResp = await _rawHttpRequest(
        'GET',
        pctUrl,
        headers: const {'Origin': 'null'},
      );
      expect(pctResp.statusCode, equals(200));
      expect(pctResp.headers['content-type'], equals('font/otf'));

      // 4. External origin is STILL blocked with 403 even with valid token.
      final evilResp = await _rawHttpRequest(
        'GET',
        zhUrl,
        headers: const {'Origin': 'https://evil.example'},
      );
      expect(evilResp.statusCode, equals(403));

      // 5. `Origin: null` with wrong session token is STILL blocked with 403.
      final badTokenUrl = zhUrl.replaceFirst(
        Server().sessionToken,
        '00000000000000000000000000000000',
      );
      final badTokenResp = await _rawHttpRequest(
        'GET',
        badTokenUrl,
        headers: const {'Origin': 'null'},
      );
      expect(badTokenResp.statusCode, equals(403));

      // 6. FontModel JSON round-trip preserves sentinels and Chinese filenames.
      final bookModel = FontModel.fromJson(
        FontModel(label: 'Follow Book', name: 'book', path: 'book').toJson(),
      );
      expect(bookModel.path, equals('book'));
      expect(bookModel.name, equals('book'));

      final customModel = FontModel(
        label: '霞鹜文楷',
        name: FontModel.cssFamilyForFileName('霞鹜文楷 (Regular) #1.ttf'),
        path: zhUrl,
      );
      final roundTripped = FontModel.fromJson(customModel.toJson());
      expect(roundTripped.litePath, equals('霞鹜文楷 (Regular) #1.ttf'));
      expect(roundTripped.name, equals(customModel.name));
      expect(roundTripped.path, equals(zhUrl));
      expect(roundTripped, equals(customModel));
    });

    test(
        'foliate-js book.js getCSS emits valid CSS with quoted @font-face and no // comments',
        () async {
      final result = await Process.run('node', [
        '-e',
        '''
const fs = require('fs');
const src = fs.readFileSync('assets/foliate-js/src/book.js', 'utf8');
const start = src.indexOf('const _escapeCssString');
const end = src.indexOf('const footnoteDialog');
const slice = src.slice(start, end);
const fn = new Function(slice + '; return { getCSS };')();
const cssCustom = fn.getCSS({
  fontSize: 1.2,
  fontName: 'anxFont_abc123',
  fontPath: 'http://127.0.0.1:9999/fonts/tok/%E9%9C%9E.ttf',
  fontWeight: 400,
  letterSpacing: 0,
  spacing: 1.5,
  textIndent: 2,
  paragraphSpacing: 1,
  fontColor: '#222222',
  backgroundColor: '#ffffff',
  justify: true,
  textAlign: 'auto',
  hyphenate: false,
  writingMode: 'auto',
  backgroundImage: '',
  flow: false,
  customCSS: '',
  customCSSEnabled: false,
  useBookStyles: false,
  headingFontSize: 1,
  codeHighlightTheme: 'default',
});
const cssBook = fn.getCSS({
  fontSize: 1.2,
  fontName: 'book',
  fontPath: 'book',
  fontWeight: 400,
  letterSpacing: 0,
  spacing: 1.5,
  textIndent: 2,
  paragraphSpacing: 1,
  fontColor: '#222222',
  backgroundColor: '#ffffff',
  justify: true,
  textAlign: 'auto',
  hyphenate: false,
  writingMode: 'auto',
  backgroundImage: '',
  flow: false,
  customCSS: '',
  customCSSEnabled: false,
  useBookStyles: false,
  headingFontSize: 1,
  codeHighlightTheme: 'default',
});
console.log(JSON.stringify({ cssCustom, cssBook }));
''',
      ]);
      expect(result.exitCode, equals(0), reason: result.stderr.toString());
      final decoded =
          jsonDecode(result.stdout.toString()) as Map<String, dynamic>;
      final cssCustom = decoded['cssCustom'] as String;
      final cssBook = decoded['cssBook'] as String;

      expect(cssCustom, contains('@font-face'));
      expect(cssCustom, contains('font-family: "anxFont_abc123"'));
      expect(
        cssCustom,
        contains(
          'src: url("http://127.0.0.1:9999/fonts/tok/%E9%9C%9E.ttf") format("truetype")',
        ),
      );
      expect(cssCustom, contains('font-weight: 100 900;'));
      expect(cssCustom, contains('body *,'));
      // Must NOT contain invalid JS single-line `//` comments inside CSS
      final cssWithoutUrls = cssCustom.replaceAll('http://', '');
      expect(cssWithoutUrls, isNot(contains('//')));

      // Follow Book mode must NOT emit broken @font-face url('book')
      expect(cssBook, isNot(contains('@font-face')));
    });
  });

  group(
      'WebDAV Sync v2 (Option A+: Per-Device + Calibre Bridge + Optional Modules)',
      () {
    late Directory tempRoot;
    late _FakeSyncV2WebdavClient server;
    // The production Sync notifier is a singleton tied to one Riverpod scope.
    final container = ProviderContainer();
    tearDownAll(container.dispose);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      tempRoot = await Directory.systemTemp.createTemp('anx_sync_v2_test_');
      testCacheDirOverride = Directory(p.join(tempRoot.path, 'cache'))
        ..createSync(recursive: true);
      testTempDirOverride = Directory(p.join(tempRoot.path, 'tmp'))
        ..createSync(recursive: true);
      testDocumentsPathOverride = p.join(tempRoot.path, 'docs');
      Directory(testDocumentsPathOverride!).createSync(recursive: true);
      documentPath = testDocumentsPathOverride!;
      server = _FakeSyncV2WebdavClient(omitPutMetadata: true);
      SyncDirtyTracker.instance.resetForTesting();
    });

    tearDown(() async {
      // The process-wide notifier can reopen a report store on an account
      // switch. It must not outlive this test's documents directory.
      await container.pump();
      await Sync().closeSyncV2StoreForTesting();
      await DBHelper.close();
      SyncClientFactory.setClientForTesting(null);
      testCacheDirOverride = null;
      testTempDirOverride = null;
      testDocumentsPathOverride = null;
      SyncDirtyTracker.instance.resetForTesting();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    group('2.0.8 safety',
        () => _safetyCases(() => tempRoot, () => server, container));

    group('2.0.12 snapshots', () => _snapshotCases(() => tempRoot));

    group('H12 excerpts', () => _excerptCases(() => tempRoot, () => server));
    group(
        'Thought undo', () => _thoughtUndoCases(() => tempRoot, () => server));

    group('A27 recently deleted',
        () => _recentlyDeletedCases(() => tempRoot, () => server));

    group('A25 replacement',
        () => _replacementCases(() => tempRoot, () => server, container));

    group('212 source',
        () => _settingsSourceCases(() => tempRoot, () => server, container));
    group('212 notifications',
        () => _notificationCases(() => tempRoot, () => server, container));

    test(
        'optional reading documents survive legacy sync, failed PUT and per-module retry',
        () async {
      final db = await _openTempAnxDb(p.join(tempRoot.path, 'reading.db'));
      final meta = SyncMetaStore(
          dbPathOverride: p.join(tempRoot.path, 'reading-meta.db'));
      try {
        final engine = SyncV2Engine(metaStore: meta);
        final prefs = Prefs();
        prefs.setSyncInfo(SyncProtocol.webdav, server.config);
        prefs.saveWebdavStatus(true);
        final account = ReadingData.account!;
        await ReadingData.roles.enable(account, true);
        await ReadingData.memories.enable(account, true);
        await CompanionCatalog.save(
            skill: false, draft: (name: 'local', body: 'private text'));
        await const PersonalMemory('42', 'private memory', [], true, null)
            .save();
        Future<SyncV2RunResult> run({bool legacy = false}) =>
            engine.runMetadataSync(
                client: server,
                localDb: db,
                options: SyncV2Options(
                    enableCalibreBridge: false,
                    computeMissingMd5: false,
                    readingData: legacy ? {} : ReadingData.enabled,
                    readingAccount: account));
        server.failWrites.add('reading-memories.json');
        final first = await run();
        expect(first.report.failedModules, {SyncV2Module.memories});
        expect(
            first.report.modules[SyncV2Module.roles], SyncV2Status.completed);
        expect(
            first.report.modules[SyncV2Module.skills], SyncV2Status.disabled);
        expect(first.report.uploaded, contains(SyncV2Module.roles));
        expect(first.report.published, isTrue);
        server.failWrites.clear();
        final retry = await run();
        expect(retry.report.uploaded, {SyncV2Module.memories});
        await retry.report.save(meta);
        expect(
            (await SyncV2Report.load(meta))!.uploaded, {SyncV2Module.memories});
        expect(await meta.getKv(SyncMetaStore.latestReportKey),
            isNot(contains('private')));
        final before = Map.of(server.files);
        expect(before.keys.where((s) => s.contains('/reading-')), hasLength(2));
        final old = await run(legacy: true);
        expect(old.success, isTrue);
        expect(server.files, equals(before));
        expect((await run()).report.uploaded, isEmpty);
        final peer = SyncMetaStore(
            dbPathOverride: p.join(tempRoot.path, 'reading-meta-b.db'));
        final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'reading-b.db'));
        try {
          SharedPreferences.setMockInitialValues({});
          await Prefs().initPrefs();
          prefs.setSyncInfo(SyncProtocol.webdav, server.config);
          prefs.saveWebdavStatus(true);
          await ReadingData.roles.enable(account, true);
          final download = await SyncV2Engine(metaStore: peer).runMetadataSync(
              client: server,
              localDb: dbB,
              options: SyncV2Options(
                  readingData: ReadingData.enabled,
                  readingAccount: account,
                  enableCalibreBridge: false,
                  computeMissingMd5: false));
          expect(download.report.applied, contains(SyncV2Module.roles));
          expect(
              CompanionCatalog.items(skill: false).single.body, 'private text');
          expect(PersonalMemory.all(), isEmpty);
        } finally {
          await dbB.close();
          await peer.close();
        }
      } finally {
        await db.close();
        await meta.close();
      }
    });

    test(
        'Missing PUT ETag/mTime produces zero popups and idempotent subsequent syncs',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'devA.db'));
      final metaA = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'metaA.db'),
      );
      try {
        await _insertBookRow(
          dbA,
          title: 'Dune',
          filePath: 'file/dune.epub',
          md5: 'md5_dune',
          position: 'cfi_1',
          percentage: 0.1,
        );
        final engine = SyncV2Engine(metaStore: metaA);

        final r1 = await engine.runMetadataSync(
          client: server,
          localDb: dbA,
          options: const SyncV2Options(
            enableCalibreBridge: false,
            computeMissingMd5: false,
          ),
        );
        expect(r1.success, isTrue);
        expect(r1.remoteStateUploaded, isTrue);

        // Next 4 repeated syncs with omitPutMetadata=true must succeed cleanly
        // with ZERO redundant uploads and ZERO conflicts!
        for (var i = 0; i < 4; i++) {
          final rn = await engine.runMetadataSync(
            client: server,
            localDb: dbA,
            options: const SyncV2Options(
              enableCalibreBridge: false,
              computeMissingMd5: false,
            ),
          );
          expect(rn.success, isTrue);
          expect(rn.remoteStateUploaded, isFalse);
          expect(rn.localDbUpdated, isFalse);
        }
      } finally {
        await dbA.close();
        await metaA.close();
      }
    });

    test(
        'History is bounded, compatible with 1.16.5 and independent of pending work',
        () async {
      final meta =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'history.db'));
      addTearDown(meta.close);
      await meta.setKv(
          'v2_latest_report',
          jsonEncode({
            'completedAt': '2026-01-01T10:00:00',
            'modules': {'library': 'completed', 'aiHistory': 'failed'},
            'booksMerged': 1,
            'notesMerged': 2,
            'readingTimeCellsUpdated': 0,
            'remoteStateUploaded': true,
          }));
      final old = await SyncV2Report.load(meta);
      expect(old!.failedModules, {SyncV2Module.aiHistory});
      expect(old.trigger, isNull);
      expect(old.changes, isEmpty);
      final start = DateTime(2026, 12, 1);
      for (var i = 0; i < 32; i++) {
        await SyncV2Report(
          completedAt: start.add(Duration(minutes: i)),
          trigger: SyncTrigger.auto,
          errors: const {SyncV2Module.aiHistory: SyncFailure.network},
          modules: old.modules,
          uploaded: const {SyncV2Module.library},
          applied: const {SyncV2Module.settings},
        ).save(meta);
      }
      await meta.close();
      final history = await SyncV2Report.history(meta);
      expect(history, hasLength(30));
      expect(history.first.completedAt, start.add(const Duration(minutes: 31)));
      expect(history.last.completedAt, start.add(const Duration(minutes: 2)));
      expect(history.first.trigger, SyncTrigger.auto);
      expect(history.first.uploaded, {SyncV2Module.library});
      expect(history.first.applied, {SyncV2Module.settings});
      expect(history.first.errors[SyncV2Module.aiHistory], SyncFailure.network);
      await meta.clearReportHistory();
      expect(await SyncV2Report.history(meta), isEmpty);
      expect((await SyncV2Report.load(meta))?.failedModules,
          {SyncV2Module.aiHistory});
    });

    for (final scenario in [
      'edit',
      'delete',
      'all',
      'keep',
      'same',
      'during',
      'legacy relay',
      'both'
    ]) {
      test(
          'Thought review on cached devices with interrupted upload: $scenario',
          () async {
        final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
        final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
        final ma =
            SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
        final mb =
            SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
        addTearDown(a.close);
        addTearDown(b.close);
        addTearDown(ma.close);
        addTearDown(mb.close);
        const opts =
            SyncV2Options(enableCalibreBridge: false, computeMissingMd5: false);
        Future<SyncV2RunResult> run(Database db, SyncMetaStore meta) =>
            SyncV2Engine(metaStore: meta)
                .runMetadataSync(client: server, localDb: db, options: opts);
        Future<void> cycle() async {
          for (final (db, meta) in [(a, ma), (b, mb)]) {
            final result = await run(db, meta);
            expect(result.success, isTrue, reason: result.errorMessage);
          }
        }

        final id = await _insertBookRow(a,
            title: 'History', filePath: 'file/history.epub');
        final ts = DateTime.now().toIso8601String();
        await a.insert('tb_notes', {
          'book_id': id,
          'content': 'private selection',
          'chapter': 'One',
          'cfi': 'epubcfi(/6/2!/4/2:5)',
          'type': 'thought:v1:user:first',
          'color': '408675',
          'reader_note': 'base',
          'create_time': ts,
          'update_time': ts,
        });
        await cycle();
        await cycle();
        Future<void> edit(Database db, String body) async {
          await db.update('tb_notes', {
            'reader_note': body,
            'update_time': DateTime.now().toIso8601String()
          });
        }

        // An ordinary sequential replacement must not restore the old wording.
        await edit(b, 'revised');
        await cycle();
        await cycle();
        for (final db in [a, b]) {
          expect((await db.query('tb_notes')).single['reader_note'], 'revised');
          expect(await ThoughtConflicts.list(db), isEmpty);
        }
        if (scenario == 'legacy relay') {
          // A cached 1.19.5 peer can combine old and revised text while retaining
          // the newer writer's exact stamp and dropping thoughtVersions.
          final source = server.files.entries
              .firstWhere((e) => e.key.endsWith('/state.json'));
          final payload =
              jsonDecode(utf8.decode(source.value)) as Map<String, dynamic>;
          final note = (payload['notes'] as Map).values.single as Map;
          expect(note.remove('thoughtVersions'), isNotNull);
          note['readerNote'] = 'revised\n---\nbase';
          payload['deviceId'] = 'legacy';
          const root = 'anx/sync_v2/devices/legacy';
          await server.writeBytes('$root/state.json',
              Uint8List.fromList(utf8.encode(jsonEncode(payload))));
          await server.writeBytes(
              '$root/manifest.json',
              Uint8List.fromList(utf8.encode(jsonEncode({
                'deviceId': 'legacy',
                'stateHash':
                    DeviceStateSnapshot.fromJson(payload).computeSemanticHash(),
              }))));
          await cycle();
          await cycle();
          for (final db in [a, b]) {
            expect(
                (await db.query('tb_notes')).single['reader_note'], 'revised');
            expect(await ThoughtConflicts.list(db), isEmpty);
          }
          await a.delete('tb_notes');
          server.offline = true;
          expect((await run(a, ma)).success, isFalse);
          expect(await a.query('tb_notes'), isEmpty);
          server.offline = false;
          await cycle();
          await cycle();
          for (final db in [a, b]) {
            expect(await db.query('tb_notes'), isEmpty);
            expect(await ThoughtConflicts.list(db), isEmpty);
          }
          expect((await run(b, mb)).remoteStateUploaded, isFalse);
          return;
        }
        final deletion = scenario == 'delete' || scenario == 'keep';
        if (deletion) {
          await a.delete('tb_notes');
        } else {
          await edit(a, 'first');
        }
        if (scenario == 'during') {
          expect((await run(a, ma)).success, isTrue);
          server.afterLocalRead = () => edit(b, 'first revised');
          expect((await run(b, mb)).success, isFalse);
          expect((await b.query('tb_notes')).single['reader_note'],
              'first revised');
        } else {
          await edit(b, scenario == 'same' ? 'first' : 'first revised');
          server.offline = true;
          expect((await run(a, ma)).success, isFalse);
          server.offline = false;
        }
        expect((await run(a, ma)).success, isTrue);
        final merged = await run(b, mb);
        expect(merged.success, isTrue, reason: merged.errorMessage);
        if (scenario != 'same') {
          expect(merged.report.changes.single.thoughtsPending, 1);
          await merged.report.save(mb);
          final saved = (await mb.reportHistory()).single;
          expect(saved, isNot(contains('first revised')));
          expect(saved, isNot(contains('private selection')));
          expect(
              (await SyncV2Report.history(mb))
                  .single
                  .changes
                  .single
                  .thoughtsPending,
              1);
        }
        await cycle();
        if (scenario == 'same') {
          for (final db in [a, b]) {
            expect(await ThoughtConflicts.list(db), isEmpty);
            expect((await db.query('tb_notes')).single['reader_note'], 'first');
          }
          return;
        }
        for (final db in [a, b]) {
          final conflict = (await ThoughtConflicts.list(db)).single;
          expect(conflict.versions.heads.values,
              unorderedEquals([deletion ? null : 'first', 'first revised']));
          expect(conflict.note.readerNote, isNot(contains('---')));
          await expectLater(
              ThoughtConflicts.checkEditable(db, conflict.note.id!),
              throwsA(isA<PendingThoughtReview>()));
        }
        final conflict = (await ThoughtConflicts.list(b)).single;
        final keep = scenario == 'delete' ? null : conflict.versions.visible;
        final all = scenario == 'all' || scenario == 'both';
        if (scenario == 'both') {
          final onA = (await ThoughtConflicts.list(a)).single;
          await ThoughtConflicts.resolve(a, onA, onA.versions.visible,
              keepAll: true);
        }
        await ThoughtConflicts.resolve(b, conflict, keep, keepAll: all);
        await expectLater(
            ThoughtConflicts.resolve(b, conflict, keep), throwsStateError);
        server.failNextManifestWrite = true;
        expect((await run(b, mb)).success, isFalse);
        await cycle();
        await cycle();
        await cycle();
        for (final db in [a, b]) {
          expect(await ThoughtConflicts.list(db), isEmpty);
          expect(
              (await db.query('tb_notes')).map((n) => n['reader_note']),
              unorderedEquals(
                  all ? ['first', 'first revised'] : [if (keep != null) keep]));
        }
        expect((await run(b, mb)).remoteStateUploaded, isFalse);
      });
    }

    test(
        'Private thoughts survive two offline writers, retry and deletion at one CFI',
        () async {
      final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(a.close);
      addTearDown(b.close);
      addTearDown(ma.close);
      addTearDown(mb.close);
      const opts =
          SyncV2Options(enableCalibreBridge: false, computeMissingMd5: false);
      Future<SyncV2RunResult> run(Database db, SyncMetaStore meta) =>
          SyncV2Engine(metaStore: meta)
              .runMetadataSync(client: server, localDb: db, options: opts);
      Future<void> cycle() async {
        expect((await run(a, ma)).success, isTrue);
        expect((await run(b, mb)).success, isTrue);
      }

      await _insertBookRow(a, title: 'Book', filePath: 'file/book.epub');
      Future<void> post(Database db, String type, String body) async {
        final ts = DateTime.now().toIso8601String();
        await db.insert('tb_notes', {
          'book_id': (await db.query('tb_books')).single['id'],
          'content': 'same selection',
          'chapter': 'One',
          'cfi': 'epubcfi(/6/2!/4/2:5)',
          'type': type,
          'color': '408675',
          'reader_note': body,
          'create_time': ts,
          'update_time': ts,
        });
      }

      await post(a, 'underline', 'legacy');
      await cycle();
      await cycle();
      server.offline = true;
      await post(a, 'thought:v1:user:first', 'first');
      await post(b, 'thought:v1:user:second', 'second');
      expect((await run(a, ma)).success, isFalse);
      server.offline = false;
      await cycle();
      await cycle();
      Future<void> checkBoth(List<String> expected) async {
        for (final db in [a, b]) {
          final rows = await db.query('tb_notes');
          expect(rows.map((r) => r['reader_note']), unorderedEquals(expected));
        }
      }

      await checkBoth(['legacy', 'first', 'second']);
      await a.delete('tb_notes',
          where: 'type = ?', whereArgs: ['thought:v1:user:first']);
      await post(b, 'thought:v1:ai:third:second', 'kept answer');
      await cycle();
      await cycle();
      await checkBoth(['legacy', 'second', 'kept answer']);
    });

    test(
        'Cached peer reports actual book progress and note changes without text or paths',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final metaA =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final metaB =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(dbA.close);
      addTearDown(dbB.close);
      addTearDown(metaA.close);
      addTearDown(metaB.close);
      const opts =
          SyncV2Options(enableCalibreBridge: false, computeMissingMd5: false);
      Future<SyncV2RunResult> syncA() => SyncV2Engine(metaStore: metaA)
          .runMetadataSync(client: server, localDb: dbA, options: opts);
      Future<SyncV2RunResult> syncB() => SyncV2Engine(metaStore: metaB)
          .runMetadataSync(client: server, localDb: dbB, options: opts);
      final id = await _insertBookRow(dbA,
          title: 'Private title',
          filePath: 'file/private-path.epub',
          position: 'private-cfi',
          percentage: .21);
      final first = await syncA();
      expect(first.success, isTrue);
      // Old peers may still advertise chapter summaries alongside the library.
      final root = 'anx/sync_v2/devices/${first.deviceId}';
      final manifest =
          jsonDecode(utf8.decode(server.files['$root/manifest.json']!));
      const key = '1234567890abcdef1234567890abcdef';
      manifest['bookMemoryHashes'] = {key: 'legacy'};
      server.files['$root/manifest.json'] =
          Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
      final oldFile = '$root/book_memory/$key.json';
      final oldBytes = Uint8List.fromList(utf8.encode('{"saved":"text"}'));
      server.files[oldFile] = oldBytes;
      final initial = await syncB();
      expect(initial.success, isTrue);
      expect(initial.report.changes.single.update, SyncBookUpdate.added);
      expect((await syncA()).success, isTrue);
      expect((await syncB()).report.changes, isEmpty);
      await dbA.update('tb_books', {
        'reading_percentage': .66,
        'last_read_position': 'private-position',
        'update_time': DateTime.now().toIso8601String(),
      });
      await dbA.insert('tb_notes', {
        'book_id': id,
        'content': 'private-quote',
        'cfi': 'private-note-position',
        'chapter': 'private-chapter',
        'type': 'highlight',
        'color': 'FFFF00',
        'reader_note': 'private-thought',
        'create_time': DateTime.now().toIso8601String(),
        'update_time': DateTime.now().toIso8601String(),
      });
      expect((await syncA()).success, isTrue);
      final merged = await syncB();
      expect(merged.report.applied, contains(SyncV2Module.library));
      expect(merged.report.uploaded, contains(SyncV2Module.library));
      expect(merged.booksMerged, 1);
      expect(merged.notesMerged, 1);
      await merged.report.save(metaB);
      final change = (await SyncV2Report.history(metaB)).single.changes.single;
      expect(change.from, .21);
      expect(change.to, .66);
      expect(change.notes, 1);
      expect(change.digest, SyncBookChange.digestOf('path:private-path.epub'));
      final raw = (await metaB.reportHistory()).single;
      expect(raw.toLowerCase(), isNot(contains('private')));
      expect(raw, isNot(contains('.epub')));
      expect((await syncB()).report.changes, isEmpty);
      expect(server.files[oldFile], oldBytes);
      expect(server.files.keys.where((path) => path.contains('/book_memory/')),
          [oldFile]);
      await dbA.delete('tb_notes');
      expect((await syncA()).success, isTrue);
      final deleted = await syncB();
      expect(deleted.notesMerged, 1);
      expect(deleted.booksMerged, 0);
      expect(deleted.report.changes.single.notes, 1);
      expect(deleted.report.changes.single.to, isNull);
    });

    test('AI failure preserves published hash, merged library and cached peers',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      // Every installation has its own root row. Distinct creation times
      // must not change the merged library when only AI needs a retry.
      for (final (db, time) in [
        (dbA, '2026-01-01 10:00:00'),
        (dbB, '2026-01-01 10:00:01')
      ]) {
        await db.update('tb_groups', {'create_time': time, 'update_time': time},
            where: 'id=0');
      }
      final metaA =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final metaB =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(dbA.close);
      addTearDown(dbB.close);
      addTearDown(metaA.close);
      addTearDown(metaB.close);
      var entriesA = <AiChatHistoryEntry>[
        const AiChatHistoryEntry(
          id: 'one',
          createdAt: 1,
          updatedAt: 1,
          serviceId: 'test',
          model: 'test',
          completed: true,
          customTitle: 'Original',
          messages: [],
        ),
      ];
      var entriesB = <AiChatHistoryEntry>[];
      const options = SyncV2Options(
        syncAiHistory: true,
        enableCalibreBridge: false,
        computeMissingMd5: false,
      );
      Future<SyncV2RunResult> syncA() => SyncV2Engine(
            metaStore: metaA,
            readLocalAiHistory: () async => entriesA,
            replaceLocalAiHistory: (entries) async => entriesA = entries,
          ).runMetadataSync(client: server, localDb: dbA, options: options);
      Future<SyncV2RunResult> syncB() => SyncV2Engine(
            metaStore: metaB,
            readLocalAiHistory: () async => entriesB,
            replaceLocalAiHistory: (entries) async => entriesB = entries,
          ).runMetadataSync(client: server, localDb: dbB, options: options);

      final first = await syncA();
      expect(first.success, isTrue);
      final root = 'anx/sync_v2/devices/${first.deviceId}';
      DeviceManifest manifest() => DeviceManifest.fromJson(jsonDecode(
            utf8.decode(server.files['$root/manifest.json']!),
          ));
      final old = manifest();
      expect((await syncB()).success, isTrue);
      expect(entriesB.single.customTitle, 'Original');
      await _insertBookRow(dbB,
          title: 'Added on B', filePath: 'file/book.epub', md5: 'book');
      expect((await syncB()).success, isTrue);
      entriesA = [
        entriesA.single.copyWith(customTitle: 'Updated', updatedAt: 2),
      ];
      server.failWrites.add('/ai_history.json');
      final failed = await syncA();
      expect(failed.success, isFalse);
      expect(failed.report.partial, isTrue);
      expect(failed.report.failedModules, {SyncV2Module.aiHistory});
      expect(failed.report.published, isTrue);
      expect(failed.errorMessage, isNotNull);
      expect(failed.localDbUpdated, isTrue);
      expect(failed.booksMerged, 1);
      expect(manifest().stateHash, isNot(old.stateHash));
      expect(manifest().aiHistoryHash, old.aiHistoryHash);
      expect((await dbA.query('tb_books')).single['title'], 'Added on B');
      expect((await metaA.listLogs()).first.summary, contains('partial'));

      final stateEtag = server.etags['$root/state.json'];
      server.failWrites.clear();
      await metaA.close();
      expect((await syncA()).success, isTrue);
      expect(server.etags['$root/state.json'], stateEtag);
      expect(manifest().aiHistoryHash, isNot(old.aiHistoryHash));
      final payload = server.files.remove('$root/ai_history.json')!;
      final missing = await syncB();
      expect(missing.report.failedModules, {SyncV2Module.aiHistory});
      expect(entriesB.single.customTitle, 'Original');
      server.files['$root/ai_history.json'] = payload;
      expect((await syncB()).success, isTrue);
      expect(entriesB.single.customTitle, 'Updated');
      expect(await dbA.query('tb_books'), hasLength(1));
    });

    test('Settings failures retry without reuploading state', () async {
      final db = await _openTempAnxDb(p.join(tempRoot.path, 'app.db'));
      final meta =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'meta.db'));
      addTearDown(db.close);
      addTearDown(meta.close);
      const key = '1234567890abcdef1234567890abcdef';
      await _insertBookRow(db,
          title: 'Book', filePath: 'file/book.epub', md5: key);
      var persona = 'original';
      final engine = SyncV2Engine(
        metaStore: meta,
        readLocalPrefsBackup: () async => {
          'aiReadingPersona': {'type': 'string', 'value': persona},
        },
      );
      Future<SyncV2RunResult> sync() => engine.runMetadataSync(
            client: server,
            localDb: db,
            options: const SyncV2Options(
              enableCalibreBridge: false,
              computeMissingMd5: false,
              syncGeneralSettings: true,
            ),
          );
      final first = await sync();
      expect(first.success, isTrue);
      final root = 'anx/sync_v2/devices/${first.deviceId}';
      final initial = Map.of(server.etags);
      persona = 'changed';
      server.failWrites.add('/settings.json');
      final failed = await sync();
      expect(failed.report.failedModules, {SyncV2Module.settings});
      expect(server.etags, initial);
      server.failWrites.clear();
      expect((await sync()).success, isTrue);
      expect(server.etags['$root/state.json'], initial['$root/state.json']);
      for (final name in ['manifest.json', 'settings.json']) {
        expect(server.etags['$root/$name'], isNot(initial['$root/$name']));
      }
    });

    test('Remote apply suppression leaves concurrent local edits pending',
        () async {
      final tracker = SyncDirtyTracker.instance;
      final apply = tracker.runSuppressed(() async {
        await Future<void>.delayed(Duration.zero);
        tracker.markCoreDirty();
      });
      tracker.markAiHistoryDirty();
      await apply;
      expect(tracker.isCoreDirty, isFalse);
      expect(tracker.isAiHistoryDirty, isTrue);
    });

    test('Automatic sync persists pending AI, manual retry retains newer edits',
        () async {
      await DBHelper.close();
      await DBHelper().initDB();
      Prefs().saveWebdavStatus(true);
      Prefs().autoSync = true;
      Prefs().syncV2Enabled = true;
      Prefs().syncCalibreBridgeEnabled = false;
      Prefs().syncCompletedToast = false;
      Prefs().syncAiHistory = true;
      Prefs().syncGeneralSettings = true;
      SyncClientFactory.setClientForTesting(server);
      final notifier = container.read(syncProvider.notifier);
      notifier.resetSyncCoordinationForTesting();
      addTearDown(() async {
        await notifier.closeSyncV2StoreForTesting();
      });
      Future<SyncV2Report> run(SyncTrigger trigger) async {
        await notifier.syncData(SyncDirection.both, null, trigger: trigger);
        final report = await container.read(syncV2ReportProvider.future);
        return report!;
      }

      final tracker = SyncDirtyTracker.instance;
      tracker.markCoreDirty();
      tracker.markAiHistoryDirty();
      tracker.markSettingsDirty();
      server.failWrites.add('/ai_history.json');
      final partial = await run(SyncTrigger.auto);
      expect(partial.trigger, SyncTrigger.auto);
      expect(partial.errors[SyncV2Module.aiHistory], SyncFailure.network);
      expect(partial.uploaded, contains(SyncV2Module.settings));
      expect(partial.uploaded, isNot(contains(SyncV2Module.aiHistory)));
      expect(partial.failedModules, {SyncV2Module.aiHistory});
      expect(partial.modules[SyncV2Module.settings], SyncV2Status.completed);
      expect(partial.modules[SyncV2Module.files], SyncV2Status.skipped);
      expect(tracker.isAiHistoryDirty, isTrue);
      expect(tracker.isSettingsDirty, isFalse);
      expect(tracker.isCoreDirty, isFalse);
      expect(notifier.lastSyncError, isNotNull);
      await notifier.closeSyncV2StoreForTesting();
      container.invalidate(syncV2ReportProvider);
      final restored = await container.read(syncV2ReportProvider.future);
      expect(restored?.modules, partial.modules);
      expect(restored?.completedAt, partial.completedAt);
      server.offline = true;
      expect((await run(SyncTrigger.manual)).failedModules,
          {SyncV2Module.library, SyncV2Module.aiHistory});
      server.offline = false;
      server.failWrites.clear();
      server.failNextManifestWrite = true;
      final unpublished = await run(SyncTrigger.manual);
      expect(unpublished.trigger, SyncTrigger.manual);
      expect(unpublished.uploaded, contains(SyncV2Module.aiHistory));
      expect(unpublished.failedModules, {SyncV2Module.manifest});
      expect(tracker.isAiHistoryDirty, isTrue);
      server.onManifestWrite = () => tracker.markAiHistoryDirty();
      expect((await run(SyncTrigger.manual)).success, isTrue);
      expect(tracker.isAiHistoryDirty, isTrue);
      expect((await run(SyncTrigger.manual)).success, isTrue);
      expect(tracker.isAiHistoryDirty, isFalse);
      expect(notifier.lastSyncError, isNull);
    });

    test(
        'manual folder order survives offline updates and resets on cached peers',
        () async {
      final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(a.close);
      addTearDown(b.close);
      addTearDown(ma.close);
      addTearDown(mb.close);
      Future<SyncV2RunResult> run(Database db, SyncMetaStore meta) =>
          SyncV2Engine(metaStore: meta).runMetadataSync(
              client: server,
              localDb: db,
              options: const SyncV2Options(
                  enableCalibreBridge: false, computeMissingMd5: false));
      Future<void> cycle() async {
        for (final (db, meta) in [(a, ma), (b, mb)]) {
          final result = await run(db, meta);
          expect(result.success, isTrue, reason: result.errorMessage);
        }
      }

      final id =
          await a.insert('tb_groups', {'name': 'series', 'parent_id': 0});
      await cycle();
      await cycle();
      await DBHelper.ensureFolderOrderColumn(a);
      Future<void> change(String order) =>
          a.update('tb_groups', {'manual_order': order},
              where: 'id = ?', whereArgs: [id]);
      Future<Object?> remoteOrder() async =>
          (await b.query('tb_groups', where: 'name = ?', whereArgs: ['series']))
              .single['manual_order'];
      final order = jsonEncode(['md5:b', 'md5:a']);
      await change(order);
      server.offline = true;
      expect((await run(a, ma)).success, isFalse);
      server.offline = false;
      await cycle();
      await cycle();
      expect(await remoteOrder(), order);
      await change('[]');
      await cycle();
      await cycle();
      expect(await remoteOrder(), '[]');
    });

    test('a second passage survives offline edits and detaches on cached peers',
        () async {
      final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(a.close);
      addTearDown(b.close);
      addTearDown(ma.close);
      addTearDown(mb.close);
      Future<SyncV2RunResult> run(Database db, SyncMetaStore meta) =>
          SyncV2Engine(metaStore: meta).runMetadataSync(
              client: server,
              localDb: db,
              options: const SyncV2Options(
                  enableCalibreBridge: false, computeMissingMd5: false));
      Future<void> cycle() async {
        for (final (db, meta) in [(a, ma), (b, mb)]) {
          final result = await run(db, meta);
          expect(result.success, isTrue, reason: result.errorMessage);
        }
      }

      // Both v7 databases predate the optional column.
      final id = await _insertBookRow(a,
          title: 'History', filePath: 'file/history.epub');
      final now = DateTime.now().toIso8601String();
      await a.insert('tb_notes', {
        'book_id': id,
        'content': 'primary',
        'chapter': 'One',
        'cfi': 'epubcfi(/6/2!/4/2:5)',
        'type': 'thought:v1:user:first',
        'color': '408675',
        'reader_note': 'base',
        'create_time': now,
        'update_time': now,
      });
      await cycle();
      await cycle();
      await DBHelper.ensureNoteReferenceColumn(a);
      final reference = jsonEncode({
        'v': 1,
        'bookKey': 'md5:other',
        'bookTitle': 'A different book',
        'chapter': 'Two',
        'cfi': 'epubcfi(/6/4!/4/2:2)',
        'content': 'second quotation'
      });
      await a.update('tb_notes', {'reference_json': reference});
      await b.update('tb_notes', {'reader_note': 'edited separately'});
      server.offline = true;
      expect((await run(a, ma)).success, isFalse);
      server.offline = false;
      await cycle();
      await cycle();
      for (final db in [a, b]) {
        final row = (await db.query('tb_notes')).single;
        expect(row['reference_json'], reference);
        expect(row['reader_note'], 'edited separately');
        expect(row['content'], 'primary');
        expect(await ThoughtConflicts.list(db), isEmpty);
      }
      await b.update('tb_notes', {'reference_json': null});
      await cycle();
      await cycle();
      expect((await a.query('tb_notes')).single['reference_json'], isNull);
      await a.delete('tb_notes');
      await cycle();
      await cycle();
      expect(await b.query('tb_notes'), isEmpty);
    });

    test('Retry publishes the first and updated manifest for a cached peer',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'devA.db'));
      final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'devB.db'));
      final metaA =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'a.db'));
      final metaB =
          SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'b.db'));
      addTearDown(dbA.close);
      addTearDown(dbB.close);
      addTearDown(metaA.close);
      addTearDown(metaB.close);

      const options = SyncV2Options(
        enableCalibreBridge: false,
        computeMissingMd5: false,
      );
      Future<SyncV2RunResult> syncA() => SyncV2Engine(metaStore: metaA)
          .runMetadataSync(client: server, localDb: dbA, options: options);
      Future<num> syncB() async {
        final result = await SyncV2Engine(metaStore: metaB)
            .runMetadataSync(client: server, localDb: dbB, options: options);
        expect(result.success, isTrue);
        return (await dbB.query('tb_books')).single['reading_percentage']
            as num;
      }

      await _insertBookRow(
        dbA,
        title: 'Book',
        filePath: 'file/book.epub',
        md5: 'md5_book',
        position: 'cfi_start',
        percentage: 0.1,
      );
      final root = 'anx/sync_v2/devices/${await metaA.getOrCreateDeviceId()}';
      final state = '$root/state.json';
      final manifest = '$root/manifest.json';

      Future<void> interruptAndRetry() async {
        final oldManifest = server.etags[manifest];
        final oldState = server.etags[state];
        server.failNextManifestWrite = true;
        final failed = await syncA();
        expect(failed.success, isFalse);
        expect(failed.errorMessage, contains('Interrupted manifest upload'));
        final newState = server.etags[state];
        expect(newState, isNotNull);
        expect(newState, isNot(oldState));
        expect(server.etags[manifest], oldManifest);
        if (oldManifest != null) {
          expect(await syncB(), 0.1, reason: 'B still uses its cached state');
        }

        await metaA.close();
        final retry = await syncA();
        expect(retry.success, isTrue);
        expect(retry.remoteStateUploaded, isFalse);
        expect(server.etags[state], newState);
        expect(server.etags[manifest], isNotNull);
        expect(server.etags[manifest], isNot(oldManifest));
      }

      await interruptAndRetry();
      expect(await syncB(), 0.1);
      expect((await syncA()).success, isTrue);
      // Cache A's post-merge manifest on B before the interrupted update.
      expect(await syncB(), 0.1);
      await dbA.update('tb_books', {
        'reading_percentage': 0.6,
        'last_read_position': 'cfi_next',
        'update_time': DateTime.now().toIso8601String(),
      });
      await interruptAndRetry();
      expect(await syncB(), 0.6);
    });

    test('Retry publishes only the manifest after a settings-only change',
        () async {
      final db = await _openTempAnxDb(p.join(tempRoot.path, 'devA.db'));
      final meta = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'a.db'));
      addTearDown(db.close);
      addTearDown(meta.close);
      var persona = 'scholar';
      final engine = SyncV2Engine(
        metaStore: meta,
        readLocalAiHistory: () async => [],
        readLocalPrefsBackup: () async => {
          'entries': {
            'aiReadingPersona': {'type': 'string', 'value': persona},
          },
        },
      );
      Future<SyncV2RunResult> sync() => engine.runMetadataSync(
            client: server,
            localDb: db,
            options: const SyncV2Options(
              enableCalibreBridge: false,
              computeMissingMd5: false,
              syncAiHistory: true,
              syncGeneralSettings: true,
            ),
          );
      final first = await sync();
      expect(first.success, isTrue);
      final root = 'anx/sync_v2/devices/${first.deviceId}';
      final path = '$root/manifest.json';
      DeviceManifest manifest() => DeviceManifest.fromJson(
            jsonDecode(utf8.decode(server.files[path]!))
                as Map<String, dynamic>,
          );
      final initial = manifest();
      expect(initial.aiHistoryHash, isNotNull);
      expect(initial.settingsHash, isNotNull);

      persona = 'concise';
      server.failNextManifestWrite = true;
      expect((await sync()).success, isFalse);
      expect(manifest().settingsHash, initial.settingsHash);
      final uploaded = Map.of(server.etags)..remove(path);
      expect((await sync()).success, isTrue);
      expect(manifest().settingsHash, isNot(initial.settingsHash));
      expect(manifest().aiHistoryHash, initial.aiHistoryHash);
      expect(Map.of(server.etags)..remove(path), uploaded);
      final published = Map.of(server.etags);
      expect((await sync()).success, isTrue);
      expect(server.etags, published);
    });

    test(
        'Two devices concurrently edit different books, merge same-highlight fields & preserve both handwritten thoughts, propagate note deletions, and sum reading time accurately without doubling legacy baseline',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'devA.db'));
      final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'devB.db'));
      final metaA = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'metaA.db'),
      );
      final metaB = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'metaB.db'),
      );

      try {
        await metaA.setDeviceName('Phone-A');
        await metaB.setDeviceName('Tablet-B');

        // Seed identical initial pre-v2 library on both devices (simulating upgrade from v1)
        for (final db in [dbA, dbB]) {
          final b1 = await _insertBookRow(
            db,
            title: 'Book One',
            filePath: 'file/b1.epub',
            md5: 'md5_b1',
            position: 'cfi_start',
            percentage: 0.10,
            updateTime: DateTime(2026, 12, 1, 10, 0),
          );
          await _insertBookRow(
            db,
            title: 'Book Two',
            filePath: 'file/b2.epub',
            md5: 'md5_b2',
            position: 'cfi_b2_start',
            percentage: 0.05,
            updateTime: DateTime(2026, 12, 1, 10, 0),
          );
          await db.insert('tb_notes', {
            'book_id': b1,
            'content': 'Shared quote',
            'cfi': 'cfi_note_1',
            'chapter': 'Ch 1',
            'type': 'highlight',
            'color': 'FFFF00',
            'reader_note': '',
            'create_time': DateTime(2026, 12, 1, 10, 0).toIso8601String(),
            'update_time': DateTime(2026, 12, 1, 10, 0).toIso8601String(),
          });
          await db.insert('tb_notes', {
            'book_id': b1,
            'content': 'To be deleted on B',
            'cfi': 'cfi_note_2',
            'chapter': 'Ch 1',
            'type': 'highlight',
            'color': 'FF0000',
            'reader_note': '',
            'create_time': DateTime(2026, 12, 1, 10, 0).toIso8601String(),
            'update_time': DateTime(2026, 12, 1, 10, 0).toIso8601String(),
          });
          // Both devices already have 3600s of historical v1 reading time!
          await db.insert('tb_reading_time', {
            'book_id': b1,
            'date': '2026-12-08',
            'reading_time': 3600,
          });
        }

        final engineA = SyncV2Engine(metaStore: metaA);
        final engineB = SyncV2Engine(metaStore: metaB);
        const opts = SyncV2Options(
          enableCalibreBridge: false,
          computeMissingMd5: false,
        );

        // Initial bootstrap sync on A and B -> historical 3600s must NOT double!
        await engineA.runMetadataSync(
            client: server, localDb: dbA, options: opts);
        await engineB.runMetadataSync(
            client: server, localDb: dbB, options: opts);
        await engineA.runMetadataSync(
            client: server, localDb: dbA, options: opts);

        Future<int> readingSum(Database db) async {
          final rows = await db.rawQuery(
            "SELECT SUM(reading_time) AS s FROM tb_reading_time WHERE date = '2026-12-08'",
          );
          return (rows.first['s'] as num?)?.toInt() ?? 0;
        }

        expect(await readingSum(dbA), equals(3600));
        expect(await readingSum(dbB), equals(3600));

        // ---- Concurrent offline edits on Device A & Device B ----
        // Device A: advances Book 1 to 50%, adds handwritten thought on note 1,
        // imports Book 3, and reads +600s on Book 1.
        await dbA.update(
          'tb_books',
          {
            'last_read_position': 'cfi_p50',
            'reading_percentage': 0.50,
            'update_time': DateTime(2026, 12, 8, 12, 0).toIso8601String(),
          },
          where: "file_md5 = 'md5_b1'",
        );
        await dbA.update(
          'tb_notes',
          {'reader_note': 'Phone-A insight'},
          where: "cfi = 'cfi_note_1'",
        );
        await _insertBookRow(
          dbA,
          title: 'Book Three (from A)',
          filePath: 'file/b3.epub',
          md5: 'md5_b3',
        );
        await dbA.rawUpdate(
          "UPDATE tb_reading_time SET reading_time = reading_time + 600 WHERE date = '2026-12-08'",
        );

        // Device B: advances Book 2 to 80%, changes note 1 color + writes
        // a DIFFERENT handwritten thought, deletes note 2, imports Book 4,
        // and reads +300s on Book 1.
        await dbB.update(
          'tb_books',
          {
            'last_read_position': 'cfi_b2_p80',
            'reading_percentage': 0.80,
            'update_time': DateTime(2026, 12, 8, 12, 5).toIso8601String(),
          },
          where: "file_md5 = 'md5_b2'",
        );
        await dbB.update(
          'tb_notes',
          {'color': '00AAFF', 'reader_note': 'Tablet-B insight'},
          where: "cfi = 'cfi_note_1'",
        );
        await dbB.delete('tb_notes', where: "cfi = 'cfi_note_2'");
        await _insertBookRow(
          dbB,
          title: 'Book Four (from B)',
          filePath: 'file/b4.epub',
          md5: 'md5_b4',
        );
        await dbB.rawUpdate(
          "UPDATE tb_reading_time SET reading_time = reading_time + 300 WHERE date = '2026-12-08'",
        );

        // Sync A -> Sync B -> Sync A
        await engineA.runMetadataSync(
            client: server, localDb: dbA, options: opts);
        final resB = await engineB.runMetadataSync(
          client: server,
          localDb: dbB,
          options: opts,
        );
        await engineA.runMetadataSync(
            client: server, localDb: dbA, options: opts);

        // Verify convergence on BOTH devices!
        for (final db in [dbA, dbB]) {
          final books = await db.query('tb_books', where: 'is_deleted = 0');
          final byMd5 = {
            for (final b in books) b['file_md5'] as String: b,
          };
          expect(byMd5.keys,
              containsAll(['md5_b1', 'md5_b2', 'md5_b3', 'md5_b4']));
          expect(byMd5['md5_b1']!['last_read_position'], equals('cfi_p50'));
          expect(byMd5['md5_b2']!['last_read_position'], equals('cfi_b2_p80'));

          final notes = await db.query('tb_notes');
          expect(notes.length, equals(1),
              reason: 'cfi_note_2 deletion must propagate');
          final sharedNote = notes.first;
          expect(sharedNote['color'], equals('00AAFF'));
          final pending = (await ThoughtConflicts.list(db)).single;
          expect(pending.versions.heads.values,
              unorderedEquals(['Phone-A insight', 'Tablet-B insight']));
          expect(sharedNote['reader_note'], pending.versions.visible);

          // Exact CRDT reading time: 3600 (legacy baseline) + 600 (A) + 300 (B) = 4500!
          expect(await readingSum(db), equals(4500));
        }

        // Verify non-blocking progress jump notice was recorded on Device B for Book 1!
        expect(resB.progressNotices.length, equals(1));
        final notice = await metaB.takeProgressNotice('md5:md5_b1');
        expect(notice, isNotNull);
        expect(notice!.previousPosition, equals('cfi_start'));
        expect(notice.syncedPosition, equals('cfi_p50'));
        expect(notice.sourceDeviceName, equals('Phone-A'));
      } finally {
        await dbA.close();
        await dbB.close();
        await metaA.close();
        await metaB.close();
      }
    });

    test(
        'anx-calibre-manager bridge seamlessly absorbs Calibre book push & KOReader progress from database7.db and projects merged local notes back with zero popups',
        () async {
      // Point DBHelper() at Device A's local database so CalibreDbBridge.pushMergedSnapshotIfNeeded
      // snapshots Device A's real SQLite DB cleanly.
      final localDbDir =
          Directory(p.join(testDocumentsPathOverride!, 'databases'))
            ..createSync(recursive: true);
      await DBHelper.close();
      final dbA = await DBHelper().initDB();
      final metaA = SyncMetaStore(
        dbPathOverride: p.join(localDbDir.path, 'sync_meta.db'),
      );

      try {
        final b1Id = await _insertBookRow(
          dbA,
          title: 'Existing Book',
          filePath: 'file/existing.epub',
          md5: 'md5_existing',
          position: 'cfi_10',
          percentage: 0.10,
        );

        final engineA = SyncV2Engine(metaStore: metaA);
        const opts = SyncV2Options(
          enableCalibreBridge: true,
          computeMissingMd5: false,
        );

        server.rejectCalibrePush = true;
        final conflict = await engineA.runMetadataSync(
          client: server,
          localDb: dbA,
          options: opts,
        );
        expect(conflict.report.partial, isTrue);
        expect(conflict.report.failedModules, {SyncV2Module.calibre});
        expect(server.files, isNot(contains(CalibreDbBridge.remoteDbPath)));
        server.rejectCalibrePush = false;

        // Retry projects the initial database7.db to anx-calibre-manager.
        final r1 = await engineA.runMetadataSync(
          client: server,
          localDb: dbA,
          options: opts,
        );
        expect(r1.success, isTrue);
        expect(r1.calibreBridgePushed, isTrue);
        expect(server.files.containsKey(CalibreDbBridge.remoteDbPath), isTrue);

        // Simulate `anx-calibre-manager` directly mutating `/anx/database7.db`
        // (pushing a new Calibre book + KOReader updating progress & reading time)!
        final calibreTmpPath = p.join(tempRoot.path, 'calibre_edit.db');
        await File(calibreTmpPath).writeAsBytes(
          server.files[CalibreDbBridge.remoteDbPath]!,
          flush: true,
        );
        final calibreDb = await databaseFactoryFfi.openDatabase(
          calibreTmpPath,
          options: OpenDatabaseOptions(readOnly: false, singleInstance: false),
        );
        await _insertBookRow(
          calibreDb,
          title: 'Calibre Pushed Book',
          filePath: 'file/calibre_new.epub',
          md5: 'md5_calibre_new',
          author: 'Calibre Author',
        );
        await calibreDb.update(
          'tb_books',
          {
            'last_read_position': 'cfi_koreader_75',
            'reading_percentage': 0.75,
            'update_time': DateTime(2026, 12, 8, 14, 0).toIso8601String(),
          },
          where: "file_md5 = 'md5_existing'",
        );
        await calibreDb.insert('tb_reading_time', {
          'book_id': b1Id,
          'date': '2026-12-08',
          'reading_time': 900,
        });
        await calibreDb.close();

        // Replace remote database7.db as anx-calibre-manager writes it on disk.
        await server.writeBytes(
          CalibreDbBridge.remoteDbPath,
          await File(calibreTmpPath).readAsBytes(),
        );

        // Concurrently, Device A adds a brand-new local note offline!
        await dbA.insert('tb_notes', {
          'book_id': b1Id,
          'content': 'Local note created offline',
          'cfi': 'cfi_local_note',
          'chapter': 'Ch 2',
          'type': 'highlight',
          'color': '00FF00',
          'reader_note': 'Must survive Calibre bridge!',
          'create_time': DateTime(2026, 12, 8, 13, 30).toIso8601String(),
          'update_time': DateTime(2026, 12, 8, 13, 30).toIso8601String(),
        });

        // Pass 2: Device A syncs -> MUST absorb Calibre book + KOReader progress
        // + 900s reading time AND preserve Device A's local note AND project
        // everything cleanly back to `/anx/database7.db`!
        final r2 = await engineA.runMetadataSync(
          client: server,
          localDb: dbA,
          options: opts,
        );
        expect(r2.success, isTrue);
        expect(r2.calibreBridgeImported, greaterThan(0));
        expect(r2.calibreBridgePushed, isTrue);

        // Verify Device A local DB has BOTH Calibre book & local note!
        final localBooks = await dbA.query('tb_books', where: 'is_deleted = 0');
        final localMd5s = localBooks.map((b) => b['file_md5']).toSet();
        expect(localMd5s, containsAll(['md5_existing', 'md5_calibre_new']));
        final existingBook =
            localBooks.firstWhere((b) => b['file_md5'] == 'md5_existing');
        expect(existingBook['last_read_position'], equals('cfi_koreader_75'));
        final localNotes = await dbA.query('tb_notes');
        expect(localNotes.length, equals(1));
        expect(localNotes.first['reader_note'],
            equals('Must survive Calibre bridge!'));

        // Verify projected `/anx/database7.db` on server ALSO has Device A's note
        // AND Calibre's pushed book!
        final verifyPath = p.join(tempRoot.path, 'verify_remote_db7.db');
        await File(verifyPath).writeAsBytes(
          server.files[CalibreDbBridge.remoteDbPath]!,
          flush: true,
        );
        final verifyDb = await databaseFactoryFfi.openDatabase(
          verifyPath,
          options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
        );
        final remoteBooks =
            await verifyDb.query('tb_books', where: 'is_deleted = 0');
        final remoteNotes = await verifyDb.query('tb_notes');
        await verifyDb.close();

        expect(
          remoteBooks.map((b) => b['file_md5']).toSet(),
          containsAll(['md5_existing', 'md5_calibre_new']),
        );
        expect(remoteNotes.length, equals(1));
        expect(remoteNotes.first['reader_note'],
            equals('Must survive Calibre bridge!'));
      } finally {
        await metaA.close();
        await DBHelper.close();
      }
    });

    test('A stale Calibre mirror cannot revive deleted thoughts or undo edits',
        () async {
      final dir = Directory(p.join(testDocumentsPathOverride!, 'databases'))
        ..createSync(recursive: true);
      await DBHelper.close();
      final db = await DBHelper().initDB();
      final meta = SyncMetaStore(dbPathOverride: p.join(dir.path, 'meta.db'));
      addTearDown(DBHelper.close);
      addTearDown(meta.close);
      final engine = SyncV2Engine(metaStore: meta);
      Future<SyncV2RunResult> sync() async {
        final result = await engine.runMetadataSync(
            client: server,
            localDb: db,
            options: const SyncV2Options(
                forceCalibreRead: true, computeMissingMd5: false));
        expect(result.success, isTrue, reason: result.errorMessage);
        return result;
      }

      final id = await _insertBookRow(db,
          title: 'Mirror', filePath: 'file/mirror.epub');
      final ts = DateTime.now().toIso8601String();
      for (final type in [
        'thought:v1:user:1',
        'thought:v1:user:2',
        'highlight'
      ]) {
        await db.insert('tb_notes', {
          'book_id': id,
          'content': 'sample',
          'chapter': 'Chapter',
          'cfi': 'epubcfi(/6/2!/4/2:5)',
          'type': type,
          'color': '408675',
          'reader_note': 'initial',
          'create_time': ts,
          'update_time': ts,
        });
      }
      final path = CalibreDbBridge.remoteDbPath;
      expect((await sync()).calibreBridgePushed, isTrue);
      final stale = await server.readBytes(path);
      await db.delete('tb_notes',
          where: 'type = ?', whereArgs: ['thought:v1:user:1']);
      await db.update('tb_notes', {'reader_note': 'new'},
          where: 'type = ?', whereArgs: ['thought:v1:user:2']);
      expect((await sync()).calibreBridgePushed, isTrue);
      await server.writeBytes(path, stale!);
      final repaired = await sync();
      expect(repaired.calibreBridgeImported, 0);
      expect(repaired.calibreBridgePushed, isTrue);
      expect((await sync()).calibreBridgePushed, isFalse);
      final copy = File(p.join(tempRoot.path, 'verified-mirror.db'));
      await copy.writeAsBytes((await server.readBytes(path))!);
      final remote = await databaseFactoryFfi.openDatabase(copy.path,
          options: OpenDatabaseOptions(singleInstance: false, readOnly: true));
      addTearDown(remote.close);
      for (final source in [db, remote]) {
        final rows = await source.query('tb_notes');
        expect({for (final row in rows) row['type']: row['reader_note']},
            {'thought:v1:user:2': 'new', 'highlight': 'initial'});
        expect(await ThoughtConflicts.list(source), isEmpty);
      }
    });

    test(
        'Opt-in AI history remaps bookId by file_md5 across devices, strips huge inline images, and grouped settings keep API keys & tablet appearance isolated by default',
        () async {
      final dbA = await _openTempAnxDb(p.join(tempRoot.path, 'optA.db'));
      final dbB = await _openTempAnxDb(p.join(tempRoot.path, 'optB.db'));
      final metaA = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'optMetaA.db'),
      );
      final metaB = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'optMetaB.db'),
      );

      try {
        // Same book gets DIFFERENT local auto-increment IDs on A (id=1) vs B (id=2)!
        final bA = await _insertBookRow(
          dbA,
          title: 'Shared AI Book',
          filePath: 'file/ai_book.epub',
          md5: 'md5_shared_ai',
        );
        await _insertBookRow(
          dbB,
          title: 'Filler Book on B',
          filePath: 'file/filler.epub',
          md5: 'md5_filler',
        );
        final bB = await _insertBookRow(
          dbB,
          title: 'Shared AI Book',
          filePath: 'file/ai_book.epub',
          md5: 'md5_shared_ai',
        );
        expect(bA, isNot(equals(bB)));

        var aiHistoryA = <AiChatHistoryEntry>[
          AiChatHistoryEntry(
            id: 'conv_1',
            serviceId: 'openai',
            model: 'gpt-4o',
            createdAt: 1000,
            updatedAt: 2000,
            completed: true,
            bookId: bA,
            bookTitle: 'Shared AI Book',
            customTitle: 'Chapter 1 Analysis',
            messages: [
              HumanChatMessage(
                content: ChatMessageContent.multiModal([
                  ChatMessageContent.text('Summarize this page'),
                  ChatMessageContent.image(
                    data: 'data:image/png;base64,${'A' * 40000}',
                  ),
                ]),
              ),
              const AIChatMessage(content: 'Here is the summary.'),
            ],
          ),
        ];
        var aiHistoryB = <AiChatHistoryEntry>[];

        final prefsA = <String, dynamic>{
          'aiReadingPersona': {'type': 'string', 'value': 'scholar'},
          'aiConfig_openai': {
            'type': 'string',
            'value': '{"api_key":"sk-secret"}'
          },
          'bookStyle': {'type': 'string', 'value': '{"fontSize":1.8}'},
        };
        final prefsB = <String, dynamic>{
          'aiReadingPersona': {'type': 'string', 'value': 'concise'},
          'bookStyle': {'type': 'string', 'value': '{"fontSize":1.1}'},
        };

        final engineA = SyncV2Engine(
          metaStore: metaA,
          readLocalAiHistory: () async => aiHistoryA,
          replaceLocalAiHistory: (items) async => aiHistoryA = items,
          readLocalPrefsBackup: () async =>
              {'schemaVersion': 1, 'entries': prefsA},
          applyLocalPrefsEntries: (entries) async => prefsA.addAll(entries),
        );
        final engineB = SyncV2Engine(
          metaStore: metaB,
          readLocalAiHistory: () async => aiHistoryB,
          replaceLocalAiHistory: (items) async => aiHistoryB = items,
          readLocalPrefsBackup: () async =>
              {'schemaVersion': 1, 'entries': prefsB},
          applyLocalPrefsEntries: (entries) async => prefsB.addAll(entries),
        );

        // Device A enables AI history + General settings (NOT API keys, NOT Appearance)
        await engineA.runMetadataSync(
          client: server,
          localDb: dbA,
          options: const SyncV2Options(
            enableCalibreBridge: false,
            syncAiHistory: true,
            syncGeneralSettings: true,
            syncAiApiKeys: false,
            syncAppearanceSettings: false,
            computeMissingMd5: false,
          ),
        );
        // Device B enables same opt-in flags (keeping its tablet appearance independent!)
        await engineB.runMetadataSync(
          client: server,
          localDb: dbB,
          options: const SyncV2Options(
            enableCalibreBridge: false,
            syncAiHistory: true,
            syncGeneralSettings: true,
            syncAiApiKeys: false,
            syncAppearanceSettings: false,
            computeMissingMd5: false,
          ),
        );

        // AI conversation synced & remapped to Device B's local bookId (bB)!
        expect(aiHistoryB.length, equals(1));
        expect(aiHistoryB.first.id, equals('conv_1'));
        expect(aiHistoryB.first.bookId, equals(bB));
        expect(aiHistoryB.first.customTitle, equals('Chapter 1 Analysis'));
        // Huge base64 payload was stripped from synced upload!
        final uploadedAiJson = utf8.decode(
          server.files.entries
              .firstWhere((e) => e.key.endsWith('/ai_history.json'))
              .value,
        );
        expect(uploadedAiJson.length, lessThan(8000));

        // General setting synced, API key excluded, tablet appearance untouched!
        expect(prefsB['aiReadingPersona']['value'], equals('scholar'));
        expect(prefsB.containsKey('aiConfig_openai'), isFalse);
        expect(prefsB['bookStyle']['value'], equals('{"fontSize":1.1}'));
      } finally {
        await dbA.close();
        await dbB.close();
        await metaA.close();
        await metaB.close();
      }
    });

    group('Book file integrity', () {
      late Sync sync;

      setUp(() async {
        await DBHelper.close();
        await DBHelper().initDB();
        await initBasePath();
        Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
        Prefs().saveWebdavStatus(true);
        Prefs().syncComicFiles = true;
        SyncClientFactory.setClientForTesting(server);
        sync = container.read(syncProvider.notifier);
        sync.resetSyncCoordinationForTesting();
        container.invalidate(syncStatusProvider);
      });

      tearDown(() async {
        await container.read(syncStatusProvider.future);
        container.invalidate(syncStatusProvider);
      });

      group('2.0.12 file tasks', () => _bookFileCases(container));

      Future<Book> sample(String name, {String? digest}) async {
        final id = await _insertBookRow(await DBHelper().initDB(),
            title: name, filePath: 'file/$name', md5: digest);
        return bookDao.selectBookById(id);
      }

      for (final extension in ['epub', 'pdf', 'cbz', 'cover']) {
        test('concurrent upload preserves both local and remote $extension',
            () async {
          final book = await sample('race.$extension');
          final relative =
              extension == 'cover' ? book.coverPath : book.filePath;
          final file = File(getBasePath(relative));
          await file.parent.create(recursive: true);
          await file.writeAsBytes([1, 2, 3]);
          final path = 'anx/data/$relative';
          server.afterFileListings = () async {
            await server.writeBytes(path, Uint8List.fromList([7, 8, 9]));
          };
          await expectLater(sync.syncFiles(),
              throwsA(isA<SyncPreconditionFailedException>()));
          expect(server.files[path], [7, 8, 9]);
          expect(await file.readAsBytes(), [1, 2, 3]);
          await sync.syncFiles();
          expect(server.files[path], [7, 8, 9]);
          expect(await file.readAsBytes(), [1, 2, 3]);
        });
      }

      test('stale cloud badge cannot discard the last copy offline', () async {
        final book = await sample('offline.cbz');
        final file = File(book.fileFullPath);
        const remote = 'anx/data/file/offline.cbz';
        await file.writeAsBytes([1, 2, 3]);
        await server.writeBytes(remote, await file.readAsBytes());
        expect(
            (await container.read(syncStatusProvider.future)).both, [book.id]);
        await server.remove(remote);
        server.offline = true;
        await sync.releaseBook(book);
        expect(await file.exists(), isTrue);
        server.offline = false;
        await sync.releaseBook(book, confirmUpload: (_, __) async => true);
        expect(server.files[remote], [1, 2, 3]);
        expect(await file.exists(), isFalse);
      });

      test('cannot release a local copy with a truncated remote', () async {
        final book = await sample('truncated.epub');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        const path = 'anx/data/file/truncated.epub';
        await server.writeBytes(path, Uint8List.fromList([1]));
        await sync.releaseBook(book);
        expect(await file.exists(), isTrue);
        expect(server.files[path], [1]);
      });

      test('same size but different contents cannot replace a local copy',
          () async {
        final book = await sample('same-size.cbz');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        const path = 'anx/data/file/same-size.cbz';
        await server.writeBytes(path, Uint8List.fromList([1, 2, 4]));
        await sync.releaseBook(book);
        expect(await file.readAsBytes(), [1, 2, 3]);
        expect(server.files[path], [1, 2, 4]);
      });

      test('switching accounts while verifying cannot delete this book',
          () async {
        final book = await sample('switch.epub');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        server.duringVerification = () =>
            SyncClientFactory.setClientForTesting(_FakeSyncV2WebdavClient());
        await sync.releaseBook(book, confirmUpload: (_, __) async => true);
        expect(await file.readAsBytes(), [1, 2, 3]);
      });

      test('turning off CBZ transfers during verification keeps both copies',
          () async {
        final book = await sample('toggle.cbz');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        server.duringVerification = () => Prefs().syncComicFiles = false;
        await sync.releaseBook(book, confirmUpload: (_, __) async => true);
        expect(await file.readAsBytes(), [1, 2, 3]);
        expect(server.files['anx/data/file/toggle.cbz'], [1, 2, 3]);
      });

      test('missing or unrelated transfer cannot break the shelf status',
          () async {
        final book = await sample('one.epub');
        await container.read(syncStatusProvider.future);
        final status = container.read(syncStatusProvider.notifier);
        expect(await status.pathToBookId('anx/data/file/one.epub.tmp'), isNull);
        expect(await status.pathToBookId('anx/data/file/one.epub'), book.id);
        expect(await status.pathToBookId('anx/data/file/missing.cbz'), isNull);
        sync.changeState(container.read(syncProvider).copyWith(
            isSyncing: true,
            fileName: 'one.jpg',
            direction: SyncDirection.download));
        try {
          container.invalidate(syncStatusProvider);
          expect((await container.read(syncStatusProvider.future)).downloading,
              isEmpty);
        } finally {
          sync.changeState(
              container.read(syncProvider).copyWith(isSyncing: false));
        }
      });

      test('batch download cannot replace an existing local file', () async {
        final book = await sample('keep.cbz');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        await server.writeBytes(
            'anx/data/file/keep.cbz', Uint8List.fromList([9]));
        await sync.downloadMultipleBooks([book.id]);
        expect(await file.readAsBytes(), [1, 2, 3]);
      });

      test('reject corrupt CBZ, clean partial and allow a corrected retry',
          () async {
        final book = await sample('retry.cbz',
            digest: '5289df737df57326fcdd22597afb1fac');
        final file = File(book.fileFullPath);
        const path = 'anx/data/file/retry.cbz';
        await server.writeBytes(path, Uint8List.fromList([1, 2, 4]));
        expect(await sync.downloadBook(book), isFalse);
        expect(await file.exists(), isFalse);
        expect(await file.parent.list().toList(), isEmpty);
        await server.writeBytes(path, Uint8List.fromList([1, 2, 3]));
        expect(await sync.downloadBook(book), isTrue);
        expect(await file.readAsBytes(), [1, 2, 3]);
      });

      test('disabled WebDAV keeps the local file', () async {
        final book = await sample('disabled.epub');
        final file = File(book.fileFullPath);
        await file.writeAsBytes([1, 2, 3]);
        Prefs().saveWebdavStatus(false);
        await sync.releaseBook(book);
        expect(await file.exists(), isTrue);
        expect(server.files, isEmpty);
      });
    });

    for (final peerPage in [1, 3]) {
      test(
          'a late sync response cannot rewind a comic the reader just turned (peer $peerPage)',
          () async {
        final phone = await _openTempAnxDb(p.join(tempRoot.path, 'phone.db'));
        final pc = await _openTempAnxDb(p.join(tempRoot.path, 'pc.db'));
        final first =
            SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'p1.db'));
        final second =
            SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'p2.db'));
        addTearDown(phone.close);
        addTearDown(pc.close);
        addTearDown(first.close);
        addTearDown(second.close);
        Future<SyncV2RunResult> run(Database db, SyncMetaStore meta) =>
            SyncV2Engine(metaStore: meta).runMetadataSync(
                client: server,
                localDb: db,
                options: const SyncV2Options(
                    enableCalibreBridge: false, computeMissingMd5: false));
        await _insertBookRow(phone,
            title: 'Page check',
            filePath: 'file/check.cbz',
            md5: 'page-check',
            position: 'cbz:1:1:8:0',
            percentage: .125);
        expect((await run(phone, first)).success, isTrue);
        expect((await run(pc, second)).success, isTrue);
        await pc.update('tb_books', {
          'title': 'New title',
          'last_read_position': 'cbz:1:$peerPage:8:0',
          'reading_percentage': peerPage / 8
        });
        expect((await run(pc, second)).success, isTrue);
        final now = DateTime.now().toIso8601String();
        server.afterLocalRead = () async {
          await phone.update('tb_books', {
            'last_read_position': 'cbz:1:6:8:0',
            'reading_percentage': .75,
            'update_time': now
          });
        };
        final result = await run(phone, first);
        expect(result.success, isTrue);
        Future<void> check(Database db) async {
          final row = (await db.query('tb_books')).single;
          expect(row['last_read_position'], 'cbz:1:6:8:0');
          expect(row['reading_percentage'], .75);
          expect(row['update_time'], now);
          expect(row['title'], 'New title');
        }

        await check(phone);
        expect(result.progressNotices, isEmpty);
        expect(result.report.changes.where((e) => e.to != null), isEmpty);
        expect((await run(pc, second)).success, isTrue);
        await check(pc);
        expect((await run(phone, first)).success, isTrue);
        await check(phone);
      });
    }

    test(
        'CBZ metadata reaches a cached peer while file transfers require opt-in',
        () async {
      await DBHelper.close();
      final db = await DBHelper().initDB();
      final peer = await _openTempAnxDb(p.join(tempRoot.path, 'peer.db'));
      final meta = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'peer-meta.db'),
      );
      addTearDown(peer.close);
      addTearDown(meta.close);
      final comicId = await _insertBookRow(
        db,
        title: 'Comic',
        filePath: 'file/story.CBZ',
        md5: 'comic-md5',
        position: 'page-4',
        percentage: .4,
      );
      final epubId = await _insertBookRow(
        db,
        title: 'Text',
        filePath: 'file/text.epub',
        md5: 'epub-md5',
      );
      final comic = await bookDao.selectBookById(comicId);
      final file = File(getBasePath(comic.filePath));
      file.parent.createSync(recursive: true);
      await file.writeAsBytes([1, 2]);
      final epub = File(getBasePath('file/text.epub'));
      await epub.writeAsBytes([3, 4]);
      const path = 'anx/data/file/story.CBZ';
      final prefs = Prefs();
      prefs.setSyncInfo(SyncProtocol.webdav, server.config);
      prefs.saveWebdavStatus(true);
      prefs.autoSync = true;
      prefs.syncV2Enabled = true;
      prefs.syncCalibreBridgeEnabled = false;
      prefs.syncCompletedToast = false;
      SyncClientFactory.setClientForTesting(server);
      final sync = container.read(syncProvider.notifier);
      sync.resetSyncCoordinationForTesting();
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await sync.closeSyncV2StoreForTesting();
        container.invalidate(syncStatusProvider);
      });
      Future<void> run(SyncTrigger trigger) =>
          sync.syncData(SyncDirection.both, null, trigger: trigger);
      Future<void> checkPeer(String position) async {
        final result = await SyncV2Engine(metaStore: meta).runMetadataSync(
          client: server,
          localDb: peer,
          options: const SyncV2Options(
            enableCalibreBridge: false,
            computeMissingMd5: false,
          ),
        );
        expect(result.success, isTrue);
        final row = (await peer.query(
          'tb_books',
          where: "title = 'Comic'",
        ))
            .single;
        expect(row['file_path'], comic.filePath);
        expect(row['last_read_position'], position);
      }

      await run(SyncTrigger.auto);
      expect(sync.lastSyncError, isNull);
      expect(server.files, isNot(contains(path)));
      expect(server.files['anx/data/file/text.epub'], [3, 4]);
      await checkPeer('page-4');
      await db.update(
        'tb_books',
        {
          'last_read_position': 'page-6',
          'reading_percentage': .6,
          'update_time': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [comicId],
      );
      SyncDirtyTracker.instance.markCoreDirty();
      server.offline = true;
      await run(SyncTrigger.manual);
      server.offline = false;
      await run(SyncTrigger.manual);
      await checkPeer('page-6');
      expect(server.files, isNot(contains(path)));
      await sync.releaseBook(comic);
      expect(await file.readAsBytes(), [1, 2]);
      expect(server.files, isNot(contains(path)));

      // No new metadata changes. Opting in must bypass the auto-sync cooldown.
      prefs.syncComicFiles = true;
      server.failWrites.add('/story.CBZ');
      await run(SyncTrigger.auto);
      expect(sync.lastSyncV2Result?.success, isFalse);
      prefs.syncComicFiles = false;
      server.failWrites.clear();
      await run(SyncTrigger.manual);
      expect(server.files, isNot(contains(path)));
      prefs.syncComicFiles = true;
      await run(SyncTrigger.auto);
      expect(server.files[path], [1, 2]);

      // Keep both copies when disabling, regardless of cached sync status.
      prefs.syncComicFiles = false;
      prefs.syncV2Enabled = false;
      server.files[path] = Uint8List.fromList([8, 9]);
      await sync.syncFiles();
      await sync.releaseBook(comic);
      expect(await file.readAsBytes(), [1, 2]);
      expect(server.files[path], [8, 9]);
      await file.delete();
      await epub.delete();
      container.invalidate(syncStatusProvider);
      expect(await sync.downloadBook(comic), isFalse);
      await sync.downloadMultipleBooks([comicId, epubId]);
      expect(await file.exists(), isFalse);
      expect(await epub.readAsBytes(), [3, 4]);
      expect(server.files[path], [8, 9]);
      prefs.syncComicFiles = true;
      expect(await sync.downloadBook(comic), isTrue);
      expect(await file.readAsBytes(), [8, 9]);
      await server.remove(path);
      prefs.syncComicFiles = false;
      await sync.syncFiles();
      expect(server.files, isNot(contains(path)));
      expect(await file.readAsBytes(), [8, 9]);
    });

    test(
        'Sync provider auto-sync with syncV2Enabled=true never invokes conflict dialog even when PUT returns null ETag',
        () async {
      await DBHelper.close();
      final db = await DBHelper().initDB();
      final bookId = await _insertBookRow(
        db,
        title: 'Provider Test Book',
        filePath: 'file/provider_test.epub',
        md5: 'md5_provider_test',
      );
      final bookFile = File(getBasePath('file/provider_test.epub'));
      bookFile.parent.createSync(recursive: true);
      await bookFile.writeAsBytes([1, 2, 3, 4]);

      Prefs().saveWebdavStatus(true);
      Prefs().autoSync = true;
      Prefs().syncV2Enabled = true;
      Prefs().syncCalibreBridgeEnabled = true;
      Prefs().syncCompletedToast = false;
      SyncClientFactory.setClientForTesting(server);

      final syncNotifier = container.read(syncProvider.notifier);
      syncNotifier.resetSyncCoordinationForTesting();

      var dialogCount = 0;
      syncNotifier.testDirectionConflictHandler = (_, __) async {
        dialogCount++;
        return SyncDirection.upload;
      };

      try {
        await syncNotifier.syncData(
          SyncDirection.both,
          null,
          trigger: SyncTrigger.auto,
        );
        await syncNotifier.syncData(
          SyncDirection.both,
          null,
          trigger: SyncTrigger.manual,
        );
        expect(dialogCount, equals(0));
        expect(syncNotifier.lastSyncError, isNull);
        expect(syncNotifier.lastSyncV2Result?.success, isTrue);

        await bookFile.delete();
        final book = await bookDao.selectBookById(bookId);
        container.invalidate(syncStatusProvider);
        final path = 'anx/data/${book.filePath}';
        server.files[path] = Uint8List(0);
        expect(await syncNotifier.downloadBook(book), isFalse);
        expect(await bookFile.exists(), isFalse);
        server.files[path] = Uint8List.fromList([1, 2, 3, 4]);
        expect(await syncNotifier.downloadBook(book), isTrue);
        expect(await bookFile.readAsBytes(), [1, 2, 3, 4]);

        await server.remove(path);
        server.failWrites.add('/provider_test.epub');
        await syncNotifier.syncData(SyncDirection.both, null,
            trigger: SyncTrigger.manual);
        final partial = await container.read(syncV2ReportProvider.future);
        expect(partial?.failedModules, {SyncV2Module.files});
        expect(syncNotifier.lastSyncV2Result?.success, isFalse);
        server.failWrites.clear();
        SyncDirtyTracker.instance.markCoreDirty();
        await syncNotifier.syncData(SyncDirection.both, null,
            trigger: SyncTrigger.auto);
        expect(server.files[path], [1, 2, 3, 4]);
        final retry = await container.read(syncV2ReportProvider.future);
        expect(retry?.success, isTrue);
      } finally {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await syncNotifier.closeSyncV2StoreForTesting();
        await DBHelper.close();
      }
    });
  });
}
