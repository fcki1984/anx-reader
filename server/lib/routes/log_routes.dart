import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:sqlite3/sqlite3.dart';

import '../auth/auth_service.dart';
import '../services/service_log.dart';
import 'api_helpers.dart';

class LogRoutes {
  LogRoutes(this.logs, this.auth);
  final ServiceLog logs;
  final AuthService auth;

  Router get router => Router()
    ..get('/api/admin/logs', _manage)
    ..patch('/api/admin/logs', _manage)
    ..delete('/api/admin/logs', _manage);

  Future<Response> _manage(Request req) async {
    if (!isWebAdmin(req)) {
      return jsonError(403, 'web_only', '请从当前云书库的网页设置打开。');
    }
    try {
      if (req.method == 'PATCH' || req.method == 'DELETE') {
        final body = await readJsonBody(req, maxBytes: 1024);
        if (auth.authenticateRequest(req, touch: false)?.sessionHash !=
            requirePrincipal(req).sessionHash) {
          return jsonError(401, 'unauthorized', '请重新登录。');
        }
        if (req.method == 'PATCH') {
          if (body.length == 1 && body['enabled'] is bool) {
            // A browser still running the previous bundle can only toggle.
            logs.configure(
                level: body['enabled'] ? LogLevel.info : LogLevel.off);
          } else {
            if (body.isEmpty ||
                body.keys.any((key) => key != 'level' && key != 'capacityMb') ||
                (body.containsKey('capacityMb') &&
                    body['capacityMb'] is! int)) {
              throw const FormatException();
            }
            final level = LogLevel.values
                .where((l) => l.label == body['level'])
                .firstOrNull;
            if (body.containsKey('level') && level == null)
              throw const FormatException();
            logs.configure(level: level, capacity: body['capacityMb'] as int?);
          }
        } else {
          if (body.length != 1 || body['confirm'] != true) {
            return jsonError(400, 'confirmation_required', '请先确认清空日志。');
          }
          await logs.clear();
        }
      }
      return jsonOk(logs.snapshot(
          since: req.method == 'GET' ? req.url.queryParameters['since'] : null,
          trace: req.method == 'GET' ? req.url.queryParameters['trace'] : null,
          before:
              req.method == 'GET' ? req.url.queryParameters['before'] : null));
    } on LogChanged {
      return jsonError(409, 'logs_changed', '日志正在清空或已经更新，请刷新查看最新记录。');
    } on FormatException {
      return jsonError(400, 'invalid_log_request', '请检查日志设置。');
    } on SqliteException {
      return jsonError(503, 'log_unavailable', '暂时无法访问日志，请检查云端存储。');
    }
  }
}
