import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/auth_service.dart';
import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../storage/hot_backups.dart';
import 'api_helpers.dart';

class EventsAndAdminRoutes {
  EventsAndAdminRoutes({
    required this.db,
    required this.auth,
    required this.eventBus,
    required this.backups,
  });

  final CloudDatabase db;
  final AuthService auth;
  final CloudEventBus eventBus;
  final HotBackups backups;

  Router router({required Handler notFoundHandler}) {
    final r = Router(notFoundHandler: notFoundHandler);
    r.get('/api/events', _sseEvents);
    r.post('/api/admin/backup', _backup);
    r.get('/api/admin/backups', _backup);
    r.put('/api/admin/backups/schedule', _backup);
    r.delete('/api/admin/backups/<name>',
        (Request req, String name) => _backup(req, name));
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

  Future<Response> _backup(Request req, [String? name]) async {
    try {
      // Preserve the existing native and web snapshot action. Inventory,
      // scheduling and deletion require a device-bound owner Web visit.
      if (req.method == 'POST') {
        final file = await backups.create();
        return jsonOk({
          'ok': true,
          'fileName': file['fileName'],
          'sizeBytes': file['sizeBytes'],
          'latestSeq': file['latestSeq'],
        });
      }
      final who = requirePrincipal(req);
      if (!isWebAdmin(req)) {
        return jsonError(403, 'web_only', '请从当前云书库的网页设置打开。');
      }
      if (req.method == 'PUT') {
        final body = await readJsonBody(req, maxBytes: 1024);
        if (auth.authenticateRequest(req, touch: false)?.sessionHash !=
            who.sessionHash) {
          return jsonError(401, 'unauthorized', '请重新登录。');
        }
        return jsonOk(backups.configure(body));
      }
      if (req.method == 'DELETE') {
        await backups.delete(name!);
        return jsonOk({'ok': true});
      }
      return jsonOk(
          {'backups': await backups.list(), 'schedule': backups.schedule});
    } on FormatException {
      return jsonError(400, 'invalid_schedule', '请检查备份时间和保留数量。');
    } on BackupError catch (error) {
      return switch (error) {
        BackupError.busy => jsonError(409, 'backup_busy', '备份操作进行中，请稍后再试。'),
        BackupError.changed =>
          jsonError(409, 'schedule_changed', '备份设置已有变化，请刷新后再试。'),
        BackupError.invalidName =>
          jsonError(400, 'invalid_backup', '请选择列表中的数据库备份。'),
        BackupError.missing =>
          jsonError(404, 'backup_missing', '备份已不存在，请刷新列表。'),
      };
    } catch (_) {
      return jsonError(500, 'backup_failed', '无法完成备份操作，请检查云端存储。');
    }
  }
}
