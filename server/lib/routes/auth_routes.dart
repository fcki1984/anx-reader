import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/auth_service.dart';
import '../db/cloud_database.dart';
import '../version.dart';
import 'api_helpers.dart';

class AuthRoutes {
  AuthRoutes({required this.auth, required this.db, this.trustedProxy});
  final String? trustedProxy;

  final AuthService auth;
  final CloudDatabase db;

  Router get publicRouter {
    final r = Router();
    r.get('/api/health', _health);
    r.post('/api/auth/login', _login);
    return r;
  }

  Router get protectedRouter {
    final r = Router();
    r.get('/api/auth/me', _me);
    r.post('/api/auth/native-visit', _nativeVisit);
    r.post('/api/auth/logout', _logout);
    r.get('/api/devices', _listDevices);
    r.patch('/api/devices/<deviceId>', _renameDevice);
    r.delete('/api/devices/<deviceId>', _revokeDevice);
    return r;
  }

  Response _health(Request req) => jsonOk({
        'status': 'ok',
        'version': cloudVersion,
        'configured': auth.isPasswordConfigured,
      });

  Future<Response> _login(Request req) async {
    if (req.headers['sec-fetch-site'] == 'cross-site') {
      return jsonError(403, 'invalid_origin', 'Open the login page directly.');
    }
    if (!auth.isPasswordConfigured) {
      return jsonError(
        503,
        'auth_not_configured',
        'Server password is not initialized. Run `anx_cloud_server init-auth`.',
      );
    }

    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req, maxBytes: 16 * 1024);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }

    final password = body['password'];
    if (password is! String || password.isEmpty) {
      return jsonError(400, 'missing_password', 'Password is required.');
    }

    final clientIp = resolveClientIp(req, trustedProxy: trustedProxy);
    final bool ok;
    try {
      ok = await auth.verifyMasterPassword(password, clientIp: clientIp);
    } on LoginRateLimitException catch (e) {
      return jsonError(
        429,
        'rate_limited',
        'Too many failed attempts. Please wait and try again.',
        headers: {'retry-after': '${e.retryAfterSeconds}'},
      );
    }
    if (!ok) {
      return jsonError(401, 'invalid_credentials', 'Invalid password.');
    }

    final mode = body['mode']?.toString() ?? 'web';
    final ua = req.headers['user-agent'] ?? '';
    if (mode == 'preview') {
      return jsonOk({
        'libraryId': db.libraryId,
        'generation': db.generation,
        'bookCount': db.db
            .select('SELECT COUNT(*) AS n FROM books WHERE is_deleted=0')
            .first['n'],
        'fileBytes': db.db
            .select('SELECT COALESCE(SUM(size_bytes),0) AS n FROM blobs')
            .first['n'],
        'supportsBookCopy': true,
        'supportsOnlineVisit': true,
        if (body['copyCatalog'] == true)
          'copyCatalog': [
            for (final r in db.db
                .select('SELECT book_key,file_md5,title,is_deleted FROM books'))
              {
                'key': r['book_key'],
                'md5': r['file_md5'],
                'title': r['title'],
                'deleted': r['is_deleted'] == 1
              }
          ],
        'sampleTitles': db.db
            .select(
                'SELECT title FROM books WHERE is_deleted=0 ORDER BY server_seq DESC LIMIT 2')
            .map((r) => r['title'])
            .toList(),
      });
    }
    if (mode == 'device') {
      if (body.containsKey('libraryId') &&
          (body['libraryId'] != db.libraryId ||
              body['generation'] != db.generation)) {
        return jsonError(409, 'library_changed', 'Preview the library again.');
      }
      final platform = body['platform']?.toString().trim();
      final deviceName = body['deviceName']?.toString().trim();
      final issued = await auth.issueDeviceToken(
        requestedDeviceId: body['deviceId']?.toString(),
        deviceName: (deviceName == null || deviceName.isEmpty)
            ? 'Anx Device'
            : deviceName,
        platform: (platform == null || platform.isEmpty) ? 'unknown' : platform,
      );
      return jsonOk({
        'mode': 'device',
        'deviceId': issued.deviceId,
        'token': issued.token,
        'libraryId': db.libraryId,
        'generation': db.generation,
      });
    }

    final deviceName = body['deviceName']?.toString().trim();
    final session = await auth.createWebSession(
      deviceName: (deviceName == null || deviceName.isEmpty)
          ? _friendlyBrowserName(ua)
          : deviceName,
      userAgent: ua,
    );
    return jsonOk(
      {
        'mode': 'web',
        'deviceId': session.deviceId,
        'libraryId': db.libraryId,
        'generation': db.generation,
      },
      headers: {
        'set-cookie': auth.buildSetCookieHeader(
          session.sessionToken,
          isHttps: isHttpsRequest(req),
        ),
      },
    );
  }

  /// Called by the app's own HTTP client. The WebView receives only the
  /// host-only HttpOnly cookie, never a token in a URL or page script.
  Future<Response> _nativeVisit(Request req) async {
    final principal = requirePrincipal(req);
    final headers = req.headers;
    if (principal.viaCookie || headers.containsKey('cookie')) {
      return jsonError(
          403, 'device_required', 'Device authentication required.');
    }
    if (headers.containsKey('origin') ||
        headers.keys.any((key) => key.startsWith('sec-fetch-'))) {
      return jsonError(403, 'invalid_origin', 'Use the native application.');
    }
    if (headers['x-anx-device'] != principal.deviceId) {
      return jsonError(409, 'device_changed', 'Reopen this session.');
    }
    final peer = req.context['shelf.io.connection_info'];
    final remote = peer is HttpConnectionInfo ? peer.remoteAddress : null;
    final proxy = InternetAddress.tryParse(trustedProxy ?? '');
    // HTTPS may terminate at the deployment's reverse proxy. If an exact
    // peer was configured it must match, even in secure-cookie deployments.
    final https = req.requestedUri.scheme == 'https' ||
        (isHttpsRequest(req) &&
            (proxy == null ? auth.secureCookie : proxy == remote));
    if (!https) {
      final host = req.requestedUri.host;
      final local = host == 'localhost' ||
          InternetAddress.tryParse(host)?.isLoopback == true;
      if (!local ||
          remote?.isLoopback != true ||
          headers.containsKey('x-forwarded-proto') ||
          headers.containsKey('x-forwarded-for') ||
          headers.containsKey('x-real-ip') ||
          headers.containsKey('forwarded')) {
        return jsonError(403, 'https_required', 'Use HTTPS for this visit.');
      }
    }
    try {
      if (req.url.hasQuery ||
          (await readJsonBody(req, maxBytes: 1024)).isNotEmpty) {
        throw const FormatException();
      }
    } on FormatException {
      return jsonError(400, 'invalid_visit', 'Unexpected visit parameters.');
    }
    final token = await auth.nativeVisit(req, principal.deviceId);
    if (token == null) {
      return jsonError(401, 'unauthorized', 'Authentication required.');
    }
    return jsonOk({
      'deviceId': principal.deviceId,
      'libraryId': db.libraryId,
      'generation': db.generation,
      'expiresIn': AuthService.nativeVisitTtl.inSeconds,
    }, headers: {
      'set-cookie':
          auth.buildSetCookieHeader(token, isHttps: https, nativeVisit: true),
    });
  }

  Response _me(Request req) {
    final principal = requirePrincipal(req);
    return jsonOk({
      'deviceId': principal.deviceId,
      'deviceName': principal.deviceName,
      'platform': principal.platform,
      'serverTimeMs': DateTime.now().millisecondsSinceEpoch,
      'libraryId': db.libraryId,
      'generation': db.generation,
      'latestSeq': db.latestSeq,
    });
  }

  Future<Response> _logout(Request req) async {
    final principal = requirePrincipal(req);
    await auth.revokeDevice(principal.deviceId);
    return jsonOk(
      {'ok': true},
      headers: {
        'set-cookie': auth.buildClearCookieHeader(isHttps: isHttpsRequest(req)),
        'clear-site-data': '"cache"',
      },
    );
  }

  Response _listDevices(Request req) {
    final principal = requirePrincipal(req);
    return jsonOk({
      'currentDeviceId': principal.deviceId,
      'devices': auth.listDevices(),
    });
  }

  Future<Response> _renameDevice(Request req, String deviceId) async {
    final body = await readJsonBody(req);
    final name = body['deviceName']?.toString().trim() ?? '';
    if (name.isEmpty || name.length > 80) {
      return jsonError(400, 'invalid_name', 'Device name must be 1–80 chars.');
    }
    await auth.renameDevice(decodePathParam(deviceId), name);
    return jsonOk({'ok': true});
  }

  Future<Response> _revokeDevice(Request req, String deviceId) async {
    final id = decodePathParam(deviceId);
    await auth.revokeDevice(id);
    return jsonOk({'ok': true, 'revokedDeviceId': id});
  }

  static String _friendlyBrowserName(String ua) {
    final lower = ua.toLowerCase();
    final browser = lower.contains('edg/')
        ? 'Edge'
        : lower.contains('chrome/')
            ? 'Chrome'
            : lower.contains('firefox/')
                ? 'Firefox'
                : lower.contains('safari/')
                    ? 'Safari'
                    : 'Web Browser';
    final os = lower.contains('android')
        ? 'Android'
        : lower.contains('iphone') || lower.contains('ipad')
            ? 'iOS'
            : lower.contains('windows')
                ? 'Windows'
                : lower.contains('mac os')
                    ? 'macOS'
                    : lower.contains('linux')
                        ? 'Linux'
                        : '';
    return os.isEmpty ? browser : '$browser ($os)';
  }
}
