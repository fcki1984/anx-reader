import 'dart:io';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import 'auth/auth_service.dart';
import 'db/cloud_database.dart';
import 'events/event_bus.dart';
import 'routes/ai_routes.dart';
import 'routes/api_helpers.dart';
import 'routes/auth_routes.dart';
import 'routes/comic_routes.dart';
import 'routes/events_routes.dart';
import 'routes/library_routes.dart';
import 'routes/notes_routes.dart';
import 'routes/search_routes.dart';
import 'routes/sync_routes.dart';
import 'routes/taxonomy_routes.dart';
import 'routes/translate_tts_routes.dart';
import 'search/fts_service.dart';
import 'services/cloud_services_config.dart';
import 'storage/blob_store.dart';
import 'storage/comic_archive.dart';

class AnxCloudApp {
  AnxCloudApp({
    required this.dataDir,
    this.webDir,
    this.foliateDir,
    this.secureCookie = false,
    this.enableRequestLog = false,
  })  : db = CloudDatabase.open(dataDir),
        blobStore = BlobStore(dataDir),
        comics = ComicArchiveService(),
        eventBus = CloudEventBus() {
    blobStore.cleanupOrphanTempFiles();
    auth = AuthService(db: db, dataDir: dataDir, secureCookie: secureCookie);
    fts = FtsSearchService(db: db, blobStore: blobStore);
    servicesConfig = CloudServicesConfigStore(db: db);
    eventBus.startKeepalive();
  }

  final String dataDir;
  final String? webDir;
  final String? foliateDir;
  final bool secureCookie;
  final bool enableRequestLog;

  final CloudDatabase db;
  final BlobStore blobStore;
  final ComicArchiveService comics;
  final CloudEventBus eventBus;
  late final AuthService auth;
  late final FtsSearchService fts;
  late final CloudServicesConfigStore servicesConfig;

  Handler buildHandler() {
    final authRoutes = AuthRoutes(auth: auth, db: db);
    final libraryRoutes = LibraryRoutes(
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
    final syncRoutes = SyncRoutes(
      db: db,
      blobStore: blobStore,
      eventBus: eventBus,
    );
    final searchRoutes = SearchRoutes(fts: fts);
    final aiRoutes = AiAndServicesRoutes(
      db: db,
      eventBus: eventBus,
      fts: fts,
      configStore: servicesConfig,
    );
    final translateTtsRoutes = TranslateAndTtsRoutes(
      db: db,
      configStore: servicesConfig,
    );
    final eventsRoutes = EventsAndAdminRoutes(
      db: db,
      eventBus: eventBus,
      dataDir: dataDir,
    );

    final protectedCascade = Cascade()
        .add(authRoutes.protectedRouter.call)
        .add(libraryRoutes.router.call)
        .add(comicRoutes.router.call)
        .add(notesRoutes.router.call)
        .add(taxonomyRoutes.router.call)
        .add(searchRoutes.router.call)
        .add(aiRoutes.router.call)
        .add(translateTtsRoutes.router.call)
        .add(syncRoutes.router.call)
        .add(eventsRoutes.router.call)
        .handler;

    Future<Response> apiHandler(Request req) async {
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

      final authedReq = req.change(context: {principalContextKey: principal});
      final res = await protectedCascade(authedReq);
      if (res.statusCode == 404 && res.headers['content-type'] == null) {
        return jsonError(404, 'not_found', 'API endpoint not found.');
      }
      return res;
    }

    Future<Response> rootHandler(Request req) async {
      final path = req.url.path;
      if (path == 'api' || path.startsWith('api/')) {
        return apiHandler(req);
      }

      if ((path == 'foliate-js' || path.startsWith('foliate-js/')) &&
          foliateDir != null) {
        final subPath = path == 'foliate-js'
            ? 'index.html'
            : path.substring('foliate-js/'.length);
        return _serveStaticFile(foliateDir!, subPath);
      }

      if (webDir != null) {
        final candidate = path.isEmpty ? 'index.html' : path;
        final staticRes = await _serveStaticFile(webDir!, candidate);
        if (staticRes.statusCode != 404) return staticRes;
        // SPA fallback for client-side routes like /read/... or /settings
        if (!p.basename(candidate).contains('.')) {
          return _serveStaticFile(webDir!, 'index.html', noCache: true);
        }
      }

      return Response.notFound('Not Found');
    }

    var pipeline = const Pipeline().addMiddleware(_securityHeadersMiddleware);
    if (enableRequestLog) {
      pipeline = pipeline.addMiddleware(logRequests());
    }
    return pipeline.addHandler(rootHandler);
  }

  static Middleware get _securityHeadersMiddleware => (Handler inner) {
        return (Request req) async {
          final res = await inner(req);
          return res.change(
            headers: {
              'x-content-type-options': 'nosniff',
              'referrer-policy': 'same-origin',
            },
          );
        };
      };

  static Future<Response> _serveStaticFile(
    String rootDir,
    String relPath, {
    bool noCache = false,
  }) async {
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
    final cacheHeader = noCache || ext == '.html'
        ? 'no-cache'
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
    await eventBus.close();
    db.close();
  }
}
