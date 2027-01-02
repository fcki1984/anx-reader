import 'services/conversation_codec.dart';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import 'auth/auth_service.dart';
import 'db/cloud_database.dart';
import 'events/event_bus.dart';
import 'routes/ai_routes.dart';
import 'routes/chat_maintenance.dart';
import 'routes/native_services.dart';
import 'routes/api_helpers.dart';
import 'routes/auth_routes.dart';
import 'routes/cabinet_routes.dart';
import 'routes/comic_routes.dart';
import 'routes/edition_routes.dart';
import 'routes/events_routes.dart';
import 'routes/library_routes.dart';
import 'routes/log_routes.dart';
import 'routes/notes_routes.dart';
import 'routes/pdf_routes.dart';
import 'routes/search_routes.dart';
import 'routes/sync_routes.dart';
import 'routes/taxonomy_routes.dart';
import 'routes/translate_tts_routes.dart';
import 'routes/upload_routes.dart';
import 'routes/web_state.dart';
import 'search/fts_service.dart';
import 'search/index_schedule.dart';
import 'services/cloud_services_config.dart';
import 'services/reading_visualization.dart';
import 'services/service_log.dart';
import 'services/service_vault.dart';
import 'storage/blob_store.dart';
import 'storage/comic_archive.dart';
import 'storage/hot_backups.dart';

class AnxCloudApp {
  AnxCloudApp({
    required this.dataDir,
    this.importDir = '/import',
    this.webDir,
    this.foliateDir,
    this.secureCookie = false,
    this.enableRequestLog = false,
    this.trustedProxy,
  })  : db = CloudDatabase.open(dataDir),
        blobStore = BlobStore(dataDir),
        comics = ComicArchiveService(),
        eventBus = CloudEventBus() {
    blobStore.cleanupOrphanTempFiles();
    auth = AuthService(db: db, dataDir: dataDir, secureCookie: secureCookie);
    fts = FtsSearchService(db: db, blobStore: blobStore);
    servicesConfig =
        CloudServicesConfigStore(db: db, vault: ServiceVault(dataDir));
    indexSchedule = IndexSchedule(fts, serving: false, logs: logs);
    eventBus.startKeepalive();
  }

  final String dataDir;
  final String importDir;
  final String? webDir;
  final String? foliateDir;
  final bool secureCookie;
  final bool enableRequestLog;
  final String? trustedProxy;

  final CloudDatabase db;
  late final logs = ServiceLog(db, echo: enableRequestLog);
  final BlobStore blobStore;
  final ComicArchiveService comics;
  final CloudEventBus eventBus;
  late final _pdf = PdfRoutes(db, blobStore, servicesConfig, eventBus);
  late final _editions = EditionRoutes(db, blobStore, eventBus);
  UploadRoutes? _uploads;
  HotBackups? _backups;
  late final AuthService auth;
  late final FtsSearchService fts;
  late final IndexSchedule indexSchedule;
  late final CloudServicesConfigStore servicesConfig;

  AiAndServicesRoutes? _aiRoutes;

  AiAndServicesRoutes _startChatService() {
    // A CLI command opening the same database must not interrupt live chats.
    // Only the server process recovers work abandoned by its predecessor.
    db.db.execute(r'''
      UPDATE ai_turns SET status='interrupted', unread=1, seq=seq+1,
        updated_at_ms=?, snapshot=json_set(snapshot, '$.error', json_object(
          'stage','server','code','server_interrupted','traceId',request_id,
          'message','服务已重启，回答中断。已保留进度，未自动重发。'))
      WHERE status='running'
    ''', [DateTime.now().millisecondsSinceEpoch]);
    return AiAndServicesRoutes(
      auth: auth,
      db: db,
      eventBus: eventBus,
      fts: fts,
      logs: logs,
      configStore: servicesConfig,
    );
  }

  Handler buildHandler() {
    indexSchedule.start();
    final authRoutes =
        AuthRoutes(auth: auth, db: db, trustedProxy: trustedProxy);
    final libraryRoutes = LibraryRoutes(
      importDir: importDir,
      db: db,
      blobStore: blobStore,
      eventBus: eventBus,
      comics: comics,
    );
    final comicRoutes = ComicRoutes(
      db: db,
      blobStore: blobStore,
      comics: comics,
    );
    final notesRoutes = NotesRoutes(db: db, eventBus: eventBus);
    final taxonomyRoutes = TaxonomyRoutes(db: db, eventBus: eventBus);
    final searchRoutes = SearchRoutes(fts: fts, schedule: indexSchedule);
    final aiRoutes = _aiRoutes ??= _startChatService();
    final syncRoutes = SyncRoutes(
      db: db,
      isReplying: aiRoutes.isReplying,
      blobStore: blobStore,
      eventBus: eventBus,
    );
    final translateTtsRoutes = TranslateAndTtsRoutes(
      db: db,
      configStore: servicesConfig,
    );
    final eventsRoutes = EventsAndAdminRoutes(
      auth: auth,
      db: db,
      eventBus: eventBus,
      backups: _backups ??= HotBackups(db, logs: logs),
    );

    final uploads = _uploads ??=
        UploadRoutes(db, auth, libraryRoutes, syncRoutes, _editions);
    final protectedCascade = Cascade()
        .add(authRoutes.protectedRouter.call)
        .add(LogRoutes(logs, auth).router.call)
        .add(libraryRoutes.router.call)
        .add(_editions.router.call)
        .add(comicRoutes.router.call)
        .add(_pdf.router.call)
        .add(notesRoutes.router.call)
        .add(WebStateRoutes(db, eventBus).router.call)
        .add(taxonomyRoutes.router.call)
        .add(CabinetRoutes(db, eventBus).router.call)
        .add(searchRoutes.router.call)
        .add(ReadingVisualizationRoutes(db).router.call)
        .add(ChatMaintenanceRoutes(db, eventBus, servicesConfig,
                isReplying: aiRoutes.isReplying)
            .router
            .call)
        .add(NativeServicesRoutes(servicesConfig, auth).router.call)
        .add(aiRoutes.router.call)
        .add(translateTtsRoutes.router.call)
        .add(syncRoutes.router.call)
        // Only fall through on an unmatched path. Both backups and uploads
        // return meaningful 404s when the requested item is missing.
        .add(eventsRoutes.router(notFoundHandler: uploads.router.call).call)
        .handler;

    Future<Response> apiHandler(Request req, Handler dispatch) async {
      // 1. Try public endpoints first (/api/health, /api/auth/login)
      final pubRes = await authRoutes.publicRouter.call(req);
      if (pubRes.statusCode != 404) return pubRes;

      // 2. Authenticate everything else under /api/
      final principal = auth.authenticateRequest(req);
      if (principal == null) {
        return jsonError(401, 'unauthorized', 'Authentication required.');
      }

      // 3. CSRF defense for Cookie-authenticated mutating requests
      const safeMethods = {'GET', 'HEAD', 'OPTIONS'};
      if (principal.viaCookie && !safeMethods.contains(req.method)) {
        final clientMarker = req.headers['x-anx-client'];
        if (clientMarker != 'web') {
          return jsonError(
            403,
            'csrf_rejected',
            'Missing X-Anx-Client header on state-changing browser request.',
          );
        }
      }

      // A tab can inherit a new cookie. Only /me may discover the library.
      // EventSource and media elements cannot set headers, so allow a pair
      // of public identifiers on safe reads (never credentials in URLs).
      final headers = req.headers;
      final query = req.url.queryParameters;
      final bound = headers.containsKey('x-anx-library') ||
          headers.containsKey('x-anx-generation');
      final read = safeMethods.contains(req.method);
      final library =
          bound || !read ? headers['x-anx-library'] : query['libraryId'];
      final generation =
          bound || !read ? headers['x-anx-generation'] : query['generation'];
      final bootstrap = req.url.path == 'api/auth/me' &&
          read &&
          !bound &&
          library == null &&
          generation == null;
      if (!bootstrap &&
          (library != db.libraryId || generation != db.generation)) {
        return jsonError(
            409, 'library_changed', 'Reopen this library before syncing.');
      }
      final device = headers['x-anx-device'];
      if (device != null && device != principal.deviceId) {
        return jsonError(409, 'device_changed', 'Reopen this session.');
      }
      final authedReq = req.change(context: {principalContextKey: principal});
      return logs.observe(authedReq, dispatch);
    }

    Future<Response> dispatch(Request req) async {
      final Response res;
      try {
        res = req.method == 'POST' &&
                req.url.path == 'api/books/import' &&
                req.headers.containsKey('x-anx-upload-id')
            ? await uploads.direct(req)
            : await protectedCascade(req);
      } on InvalidReadingRecord {
        return jsonError(400, 'invalid_reading_record', '条目格式无效，请检查内容、长度和规则。');
      } on ServicesChanged {
        return jsonError(409, 'services_changed', '云端服务配置已变更，请重新确认。');
      } on ServiceKeyUnavailable {
        return jsonError(503, 'service_key_unavailable',
            '服务配置无法解锁。请先恢复 secrets/services.key，或确认后重新配置。');
      } on ReadingDataConflict {
        return jsonError(409, 'reading_item_changed', '该条目已在其他设备修改或删除，请刷新后核对。');
      } on NoteWriteConflict {
        return jsonError(409, 'note_changed', '笔记已发生变化，请核对后再处理。');
      } on ConversationConflict {
        return jsonError(409, 'conversation_changed', '会话已更新，请刷新后再试。');
      }
      if (res.statusCode == 404 && res.headers['content-type'] == null) {
        return jsonError(404, 'not_found', 'API endpoint not found.');
      }
      return res;
    }

    Future<Response> rootHandler(Request req) async {
      final path = req.url.path;
      if (path == 'api' || path.startsWith('api/')) {
        return apiHandler(req, dispatch);
      }

      if ((path == 'foliate-js' || path.startsWith('foliate-js/')) &&
          foliateDir != null) {
        final subPath = path == 'foliate-js'
            ? 'index.html'
            : path.substring('foliate-js/'.length);
        return _serveStaticFile(req, foliateDir!, subPath);
      }

      if (webDir != null) {
        final candidate = path.isEmpty ? 'index.html' : path;
        final staticRes = await _serveStaticFile(req, webDir!, candidate);
        if (staticRes.statusCode != 404) return staticRes;
        // SPA fallback for client-side routes like /read/... or /settings
        if (!p.basename(candidate).contains('.')) {
          return _serveStaticFile(req, webDir!, 'index.html');
        }
      }

      return Response.notFound('Not Found');
    }

    return const Pipeline()
        .addMiddleware(_securityHeadersMiddleware)
        .addHandler(rootHandler);
  }

  static Middleware get _securityHeadersMiddleware => (Handler inner) {
        return (Request req) async {
          final res = await inner(req);
          return res.change(
            headers: {
              'x-content-type-options': 'nosniff',
              'referrer-policy': 'no-referrer',
              'cross-origin-resource-policy': 'same-origin',
              if (req.url.path.startsWith('api/')) ...{
                if ((res.statusCode == 200 || res.statusCode == 304) &&
                    res.headers['cache-control'] == privateFileCache) ...{
                  'cache-control': privateFileCache,
                  'vary':
                      'Cookie, Authorization, X-Anx-Library, X-Anx-Generation',
                } else
                  'cache-control': 'private, no-store, no-transform',
                // A direct visit to book data (including SVG covers) must
                // not create a scriptable document on the app's origin.
                'content-security-policy':
                    "sandbox; default-src 'none'; img-src data:; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
              } else ...{
                'content-security-policy':
                    "object-src 'none'; base-uri 'self'; frame-ancestors 'self'; form-action 'self'",
              },
            },
          );
        };
      };

  static final _versionedAsset = RegExp(
    r'^(?:engine/[a-f0-9]{20}/src/|assets/[^/]+-[A-Za-z0-9_-]{8}\.[a-z0-9]+$)',
  );

  static Future<Response> _serveStaticFile(
    Request request,
    String rootDir,
    String relPath,
  ) async {
    final normalized = p.posix.normalize(relPath.replaceAll('\\', '/'));
    if (normalized.startsWith('..') || p.posix.isAbsolute(normalized)) {
      return Response.forbidden('Forbidden');
    }
    final file = File(p.join(rootDir, normalized));
    if (!await file.exists()) {
      return Response.notFound('Not Found');
    }
    final ext = p.extension(file.path).toLowerCase();
    final mimeType = switch (ext) {
      '.js' || '.mjs' => 'application/javascript; charset=utf-8',
      '.css' => 'text/css; charset=utf-8',
      '.html' => 'text/html; charset=utf-8',
      '.json' => 'application/json; charset=utf-8',
      '.svg' => 'image/svg+xml',
      '.wasm' => 'application/wasm',
      '.woff2' => 'font/woff2',
      '.otf' => 'font/otf',
      '.ttf' => 'font/ttf',
      _ => lookupMimeType(file.path) ?? 'application/octet-stream',
    };
    final versioned = _versionedAsset.hasMatch(normalized);
    // The HTML shell, reader bridge and unversioned code must be revalidated
    // together on upgrade. Only the small public entry points take this path.
    if (!versioned && const {'.html', '.js', '.mjs', '.css'}.contains(ext)) {
      final bytes = await file.readAsBytes();
      final etag = 'W/"${sha256.convert(bytes)}"';
      final headers = {'etag': etag, 'cache-control': 'no-cache'};
      if ((request.method == 'GET' || request.method == 'HEAD') &&
          request.headers['if-none-match']?.split(',').any(
                  (value) => value.trim() == etag || value.trim() == '*') ==
              true) {
        return Response.notModified(headers: headers);
      }
      return Response.ok(bytes, headers: {...headers, 'content-type': mimeType});
    }
    final cacheHeader = versioned
        ? 'public, max-age=31536000, immutable'
        : 'public, max-age=86400';
    return Response.ok(
      file.openRead(),
      headers: {
        'content-type': mimeType,
        'content-length': '${await file.length()}',
        'cache-control': cacheHeader,
      },
    );
  }

  Future<void> close() async {
    indexSchedule.stop();
    await _backups?.close();
    await _aiRoutes?.close();
    await _uploads?.close();
    await _pdf.close();
    await _editions.close();
    await fts.close();
    await indexSchedule.idle;
    await eventBus.close();
    logs.close();
    db.close();
  }
}
