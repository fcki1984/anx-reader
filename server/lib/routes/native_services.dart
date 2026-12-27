import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/auth_service.dart';
import '../services/cloud_services_config.dart';
import '../services/model_transport.dart';
import '../services/web_lookup.dart';
import 'api_helpers.dart';

/// SDK adapters on the device retain their own tool protocol, local context
/// and UI. Only the server knows the actual upstream URL and credentials.
class NativeServicesRoutes {
  NativeServicesRoutes(this.config, this.auth);
  final CloudServicesConfigStore config;
  final AuthService auth;

  Router get router => Router()
    ..post('/api/services/model/<id>', _model)
    ..post('/api/services/search', _search);

  Response? _reject(Request req) {
    final principal = requirePrincipal(req);
    if (principal.viaCookie)
      return jsonError(403, 'device_required', '请使用已授权的客户端。');
    if (auth.authenticateRequest(req, touch: false)?.deviceId !=
        principal.deviceId) {
      return jsonError(401, 'unauthorized', '请重新登录。');
    }
    final version = req.headers['x-anx-services-version'];
    if (version == null || !config.accepts(version)) {
      return jsonError(409, 'services_changed', '请确认最新服务配置后重试。');
    }
    return null;
  }

  Future<Response> _model(Request req, String id) async {
    if (_reject(req) case final Response error) return error;
    final headers = req.headers;
    final live = headers['x-anx-stream'] == '1';
    final affinity = headers['x-anx-affinity'];
    late final Json body;
    late final Json provider;
    try {
      final model = utf8.decode(base64Url.decode(headers['x-anx-model'] ?? ''));
      if (model.trim().isEmpty ||
          !const ['0', '1'].contains(headers['x-anx-stream']) ||
          (affinity != null && !RegExp(r'^[0-9a-f]{64}$').hasMatch(affinity))) {
        throw const FormatException();
      }
      final choice =
          config.modelChoice(jsonEncode([decodePathParam(id), model]));
      if (choice == null ||
          choice['baseUrl'] == '' ||
          choice['protocol'] != headers['x-anx-protocol']) {
        throw const FormatException();
      }
      provider = choice;
      body = await readJsonBody(req, maxBytes: 32 * 1024 * 1024);
      final gemini = provider['protocol'] == 'gemini';
      if (gemini
          ? body['contents'] is! List ||
              body.containsKey('stream') ||
              (body.containsKey('model') && body['model'] != model)
          : body['model'] != model || (body['stream'] ?? false) != live) {
        throw const FormatException();
      }
    } on FormatException {
      return jsonError(400, 'bad_request', '请核对服务、模型和请求格式。');
    }
    if (_reject(req) case final Response error) return error;
    final client = http.Client();
    const timeout = chatIdleTimeout;
    final revoked = Completer<void>();
    void recheck() {
      if (!revoked.isCompleted &&
          auth.authenticateRequest(req, touch: false)?.deviceId !=
              requirePrincipal(req).deviceId) {
        revoked.complete();
      }
    }

    final unsubscribe = auth.onCredentialsChanged(recheck);
    // Expiry and CLI resets can happen without a local notification.
    final watch = Timer.periodic(const Duration(seconds: 1), (_) => recheck());
    void release() {
      watch.cancel();
      unsubscribe();
      client.close();
    }

    var streaming = false;
    try {
      final key = await config.acquire(provider,
          affinity: affinity, allowed: () => _reject(req) == null);
      if (_reject(req) case final Response error) return error;
      final request = modelRequest(provider, key, live, abort: revoked.future)
        ..body = jsonEncode(body);
      final result = await client.send(request).timeout(timeout);
      if (result.statusCode < 200 || result.statusCode >= 300) {
        // Do not reflect upstream headers, body, request address or keys.
        final status = result.statusCode >= 400 && result.statusCode <= 599
            ? result.statusCode
            : 502;
        return jsonError(status, 'model_error', '模型服务请求失败。');
      }
      if (_reject(req) case final Response error) return error;
      Stream<List<int>> chunks() async* {
        try {
          await for (final bytes in result.stream.timeout(timeout)) {
            if (_reject(req) != null) return;
            yield bytes;
          }
        } on http.RequestAbortedException {
          if (!revoked.isCompleted) rethrow;
        } finally {
          release();
        }
      }

      final response = Response.ok(chunks(), headers: {
        'content-type': live
            ? 'text/event-stream; charset=utf-8'
            : 'application/json; charset=utf-8',
        'cache-control': 'private, no-store',
        'x-accel-buffering': 'no',
      }, context: {'shelf.io.buffer_output': false});
      streaming = true;
      return response;
    } on ServicesChanged {
      return _reject(req) ??
          jsonError(409, 'services_changed', '请确认最新服务配置后重试。');
    } on http.RequestAbortedException {
      return _reject(req) ?? jsonError(502, 'model_error', '模型服务请求失败。');
    } on TimeoutException {
      return jsonError(504, 'model_timeout', '模型服务响应超时。');
    } catch (_) {
      return jsonError(502, 'model_error', '无法连接模型服务。');
    } finally {
      if (!streaming) release();
    }
  }

  Future<Response> _search(Request req) async {
    if (_reject(req) case final Response error) return error;
    final client = http.Client();
    final abort = Completer<void>();
    try {
      final payload = await readJsonBody(req, maxBytes: 4096);
      if (_reject(req) case final Response error) return error;
      final term = payload['query'], count = payload['max_results'] ?? 5;
      if (term is! String || count is! int || count < 1 || count > 5)
        throw const FormatException();
      final hits = await webLookup(
          client, config.loadRawConfig()['search'], term, abort.future,
          count: count);
      if (_reject(req) case final Response error) return error;
      return jsonOk({
        'results': [
          for (final hit in hits)
            {
              'title': hit['title'],
              'url': hit['url'],
              'content': hit['snippet']
            }
        ]
      });
    } on FormatException {
      return jsonError(400, 'search_unavailable', '请检查搜索词或搜索服务。');
    } catch (_) {
      return jsonError(502, 'search_unavailable', '搜索服务不可用。');
    } finally {
      abort.complete();
      client.close();
    }
  }
}
