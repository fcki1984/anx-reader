import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/auth_service.dart';
import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

class EventsAndAdminRoutes {
  EventsAndAdminRoutes({
    required this.db,
    required this.auth,
    required this.eventBus,
    required this.dataDir,
  });

  final CloudDatabase db;
  final AuthService auth;
  final CloudEventBus eventBus;
  final String dataDir;

  Router get router {
    final r = Router();
    r.get('/api/events', _sseEvents);
    r.post('/api/admin/backup', _createBackup);
    return r;
  }

  Response _sseEvents(Request req) {
    final sinceRaw =
        req.headers['last-event-id'] ?? req.url.queryParameters['since'];
    final since =
        (int.tryParse(sinceRaw ?? '') ?? db.latestSeq).clamp(0, db.latestSeq);
    final replay = since < db.latestSeq
        ? db.replayEventsSince(since)
        : const <CloudSyncEvent>[];
    final stream = eventBus
        .subscribe(
          replayEvents: replay,
          currentSeq: db.latestSeq,
          webRevision: db.webRevision,
          resumeFrom: since,
          // Native sync already ignores its own notifications. Web tabs can
          // share a device and still need each other's events.
          ignoreDevice: req.url.queryParameters['excludeSelf'] == '1'
              ? requirePrincipal(req).deviceId
              : null,
          // Check an existing stream before every event and heartbeat as well.
          // Logout, revocation or expiry must also stop previously opened tabs.
        )
        .takeWhile((_) => auth.authenticateRequest(req, touch: false) != null);
    return Response.ok(
      stream,
      headers: {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-transform',
        'connection': 'keep-alive',
        'x-accel-buffering': 'no',
      },
      context: {'shelf.io.buffer_output': false},
    );
  }

  Future<Response> _createBackup(Request req) async {
    final backupsDir = p.join(dataDir, 'backups');
    final file = await db.createHotBackup(backupsDir);
    return jsonOk({
      'ok': true,
      'fileName': p.basename(file.path),
      'sizeBytes': await file.length(),
      'latestSeq': db.latestSeq,
    });
  }
}
