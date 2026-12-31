import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import 'password_hasher.dart';

class AuthPrincipal {
  const AuthPrincipal({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.viaCookie,
    this.webLogin = false,
    this.sessionHash,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final bool viaCookie;
  final bool webLogin;
  final String? sessionHash;
}

class LoginRateLimitException implements Exception {
  const LoginRateLimitException(this.retryAfterSeconds);
  final int retryAfterSeconds;
}

class AuthService {
  AuthService({
    required this.db,
    required this.dataDir,
    this.secureCookie = false,
  });

  final CloudDatabase db;
  final String dataDir;
  final bool secureCookie;

  static const String sessionCookieName = 'anx_session';
  // Existing temporary reader visits use this server-assigned marker. Never
  // infer their origin from a request header or a device's supplied platform.
  static const _nativeVisitAgent = 'Anx Reader';
  static const Duration sessionTtl = Duration(days: 30);
  static const Duration nativeVisitTtl = Duration(hours: 2);
  static const int maxFailedAttempts = 5;
  static const Duration lockoutWindow = Duration(minutes: 5);
  static const _uuid = Uuid();

  final Map<String, List<int>> _failedAttemptsByIp = {};
  Future<void> _loginQueue = Future<void>.value();

  // An upstream may be completely silent when this server revokes a token.
  // Notify only active requests, after the authentication write commits.
  final _listeners = <void Function()>{};
  void Function() onCredentialsChanged(void Function() listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void _notifyCredentialsChanged() {
    for (final listener in _listeners.toList()) {
      listener();
    }
  }

  String get authFilePath => p.join(dataDir, 'auth.json');

  bool get isPasswordConfigured => _loadPasswordHash() != null;

  String? _loadPasswordHash() {
    // init-auth commits both records. A partial restore, damaged file or
    // interrupted password reset must not revive an earlier credential.
    final expected = db.getMeta('auth_hash');
    if (expected.isEmpty) return null;
    try {
      final stored = jsonDecode(File(authFilePath).readAsStringSync());
      if (stored is Map && stored['passwordHash'] == expected) return expected;
    } catch (_) {}
    return null;
  }

  Future<void> setMasterPassword(String password) async {
    if (password.length < 8 || utf8.encode(password).length > 4096) {
      throw ArgumentError('Use at least 8 characters and at most 4096 bytes');
    }
    final hash = PasswordHasher.hashPassword(password);
    final tmp = File('$authFilePath.${_uuid.v4()}.tmp');
    tmp.parent.createSync(recursive: true);
    tmp.createSync(exclusive: true);
    try {
      if ((Platform.isLinux || Platform.isMacOS) &&
          (await Process.run('chmod', ['600', tmp.path])).exitCode != 0) {
        throw FileSystemException('Cannot secure auth.json');
      }
      tmp.writeAsStringSync(
          jsonEncode({
            'passwordHash': hash,
            'updatedAt': DateTime.now().toUtc().toIso8601String(),
          }),
          flush: true);
      await db.writeTxn(() {
        db.setMeta('auth_hash', hash);
        db.db.execute('DELETE FROM web_sessions');
        db.db.execute(
            'UPDATE devices SET revoked_at_ms = ? WHERE revoked_at_ms IS NULL',
            [DateTime.now().millisecondsSinceEpoch]);
        tmp.renameSync(authFilePath);
      });
      _failedAttemptsByIp.clear();
      _notifyCredentialsChanged();
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  void _checkRateLimit(String clientIp) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - lockoutWindow.inMilliseconds;
    if (_failedAttemptsByIp.length > 1024) {
      _failedAttemptsByIp
          .removeWhere((_, times) => times.isEmpty || times.last < cutoff);
    }
    final attempts = (_failedAttemptsByIp[clientIp] ?? [])
      ..removeWhere((ts) => ts < cutoff);
    _failedAttemptsByIp[clientIp] = attempts;
    if (attempts.length >= maxFailedAttempts) {
      final oldest = attempts.first;
      final retrySec =
          ((oldest + lockoutWindow.inMilliseconds - now) / 1000).ceil();
      throw LoginRateLimitException(retrySec < 1 ? 1 : retrySec);
    }
  }

  void _recordFailure(String clientIp) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _failedAttemptsByIp.putIfAbsent(clientIp, () => []).add(now);
  }

  void _clearFailures(String clientIp) {
    _failedAttemptsByIp.remove(clientIp);
  }

  // Pass only the two strings to the isolate. Never capture the database.
  static Future<bool> _verify(String password, String encoded) =>
      Isolate.run(() => PasswordHasher.verifyPassword(password, encoded));

  Future<bool> verifyMasterPassword(String password,
      {required String clientIp}) async {
    // Preserve the previous serial rate-limit checks and bound the number
    // of concurrent password computations while freeing the HTTP event loop.
    final previous = _loginQueue;
    final done = Completer<void>();
    _loginQueue = done.future;
    try {
      await previous;
      _checkRateLimit(clientIp);
      final encoded = _loadPasswordHash();
      if (encoded == null) return false;
      final ok = await _verify(password, encoded);
      if (_loadPasswordHash() != encoded) return false;
      if (ok) {
        _clearFailures(clientIp);
      } else {
        _recordFailure(clientIp);
      }
      return ok;
    } finally {
      done.complete();
    }
  }

  /// Registers or refreshes a device and issues a revocable Bearer token.
  Future<({String deviceId, String token})> issueDeviceToken({
    String? requestedDeviceId,
    required String deviceName,
    required String platform,
  }) async {
    final deviceId = (requestedDeviceId != null &&
            RegExp(r'^[A-Za-z0-9_-]{3,128}$').hasMatch(requestedDeviceId))
        ? requestedDeviceId
        : '${platform}_${_uuid.v4().replaceAll('-', '').substring(0, 12)}';
    final token = PasswordHasher.randomToken(bytes: 32, prefix: 'anx_dev_');
    final tokenHash = PasswordHasher.sha256Hex(token);
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.writeTxn(() {
      db.db.execute(
        '''
        INSERT INTO devices
          (device_id, device_name, platform, token_hash, created_at_ms, last_seen_ms, revoked_at_ms)
        VALUES (?, ?, ?, ?, ?, ?, NULL)
        ON CONFLICT(device_id) DO UPDATE SET
          device_name = excluded.device_name,
          platform = excluded.platform,
          token_hash = excluded.token_hash,
          last_seen_ms = excluded.last_seen_ms,
          revoked_at_ms = NULL
        ''',
        [deviceId, deviceName, platform, tokenHash, now, now],
      );
      // Re-login replaces this device's credential, including any WebView
      // visit issued from its previous token.
      db.db.execute('DELETE FROM web_sessions WHERE device_id = ?', [deviceId]);
    });

    if (requestedDeviceId == deviceId) _notifyCredentialsChanged();
    return (deviceId: deviceId, token: token);
  }

  /// Renew the same visit while a reader is open, including its event stream.
  /// Only the device can renew it. As with ordinary browser logins, SQLite
  /// holds a hash, never a reusable cookie or the device's bearer credential.
  Future<String?> nativeVisit(Request request, String deviceId) =>
      db.writeTxn(() {
        // A re-login or revocation may have committed since the router check.
        final owner = authenticateRequest(request, touch: false);
        if (owner == null ||
            owner.viaCookie ||
            owner.deviceId != deviceId ||
            request.headers['x-anx-device'] != deviceId ||
            request.headers['x-anx-library'] != db.libraryId ||
            request.headers['x-anx-generation'] != db.generation) {
          return null;
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        final rows = db.db.select('''
          SELECT created_at_ms, expires_at_ms, session_hash
          FROM web_sessions WHERE device_id = ?
        ''', [deviceId]);
        final previous = rows.singleOrNull;
        final active = previous != null && previous['expires_at_ms'] > now;
        final created = active ? previous['created_at_ms'] as int : now;
        // Scope the MAC to this visit and application. The input key is a
        // random device token, not its stored hash. No server secret or
        // plaintext session cache is needed to reproduce an active cookie.
        final bearer = request.headers['authorization']!.substring(7).trim();
        final context = jsonEncode([
          'anx/native-visit/v1',
          db.libraryId,
          db.generation,
          deviceId,
          created
        ]);
        final mac =
            Hmac(sha256, utf8.encode(bearer)).convert(utf8.encode(context));
        final token =
            'anx_web_${base64Url.encode(mac.bytes).replaceAll('=', '')}';
        final hash = PasswordHasher.sha256Hex(token);
        final expires = now + nativeVisitTtl.inMilliseconds;
        if (active) {
          if (previous['session_hash'] != hash) return null;
          db.db.execute(
              'UPDATE web_sessions SET expires_at_ms=? WHERE session_hash=?',
              [expires, hash]);
        } else {
          db.db.execute(
              'DELETE FROM web_sessions WHERE device_id=?', [deviceId]);
          db.db.execute('''
            INSERT INTO web_sessions
              (session_hash, device_id, user_agent, created_at_ms, expires_at_ms)
            VALUES (?, ?, ?, ?, ?)
          ''', [hash, deviceId, _nativeVisitAgent, created, expires]);
        }
        return token;
      });

  /// Creates a Web HttpOnly Cookie session backed by a revocable web device row.
  Future<({String deviceId, String sessionToken})> createWebSession({
    required String deviceName,
    required String userAgent,
  }) async {
    final deviceId = 'web_${_uuid.v4().replaceAll('-', '').substring(0, 12)}';
    final sessionToken =
        PasswordHasher.randomToken(bytes: 32, prefix: 'anx_web_');
    final sessionHash = PasswordHasher.sha256Hex(sessionToken);
    final deviceTokenHash =
        PasswordHasher.sha256Hex(PasswordHasher.randomToken(bytes: 24));
    final now = DateTime.now().millisecondsSinceEpoch;
    final expires = now + sessionTtl.inMilliseconds;

    await db.writeTxn(() {
      db.db.execute(
        '''
        INSERT INTO devices
          (device_id, device_name, platform, token_hash, created_at_ms, last_seen_ms, revoked_at_ms)
        VALUES (?, ?, 'web', ?, ?, ?, NULL)
        ''',
        [deviceId, deviceName, deviceTokenHash, now, now],
      );
      db.db.execute(
        '''
        INSERT INTO web_sessions
          (session_hash, device_id, user_agent, created_at_ms, expires_at_ms)
        VALUES (?, ?, ?, ?, ?)
        ''',
        [
          sessionHash,
          deviceId,
          userAgent == _nativeVisitAgent ? 'Web ($userAgent)' : userAgent,
          now,
          expires,
        ],
      );
    });

    return (deviceId: deviceId, sessionToken: sessionToken);
  }

  Future<void> revokeSession(String sessionHash) async {
    await db.writeTxn(() {
      db.db.execute(
        'DELETE FROM web_sessions WHERE session_hash = ?',
        [sessionHash],
      );
    });
    _notifyCredentialsChanged();
  }

  Future<void> revokeDevice(String deviceId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.writeTxn(() {
      db.db.execute(
        'UPDATE devices SET revoked_at_ms = ? WHERE device_id = ?',
        [now, deviceId],
      );
      db.db.execute('DELETE FROM web_sessions WHERE device_id = ?', [deviceId]);
    });
    _notifyCredentialsChanged();
  }

  Future<void> renameDevice(String deviceId, String newName) async {
    await db.writeTxn(() {
      db.db.execute(
        'UPDATE devices SET device_name = ? WHERE device_id = ?',
        [newName, deviceId],
      );
    });
  }

  List<Map<String, dynamic>> listDevices() {
    final rows = db.db.select(
      '''
      SELECT device_id, device_name, platform, created_at_ms, last_seen_ms, revoked_at_ms
      FROM devices d
      WHERE revoked_at_ms IS NULL AND (platform <> 'web' OR d.device_id IN (
        SELECT device_id FROM web_sessions WHERE expires_at_ms >= ?
      ))
      ORDER BY last_seen_ms DESC
      ''',
      [DateTime.now().millisecondsSinceEpoch],
    );
    return [
      for (final r in rows)
        {
          'deviceId': r['device_id'],
          'deviceName': r['device_name'],
          'platform': r['platform'],
          'createdAtMs': r['created_at_ms'],
          'lastSeenMs': r['last_seen_ms'],
          'revoked': r['revoked_at_ms'] != null,
          'revokedAtMs': r['revoked_at_ms'],
        },
    ];
  }

  AuthPrincipal? authenticateRequest(Request req, {bool touch = true}) {
    final authHeader = req.headers['authorization'];
    if (authHeader != null && authHeader.toLowerCase().startsWith('bearer ')) {
      final token = authHeader.substring(7).trim();
      if (token.isEmpty) return null;
      final hash = PasswordHasher.sha256Hex(token);
      final rows = db.db.select(
        '''
        SELECT device_id, device_name, platform, revoked_at_ms
        FROM devices
        WHERE token_hash = ?
        ''',
        [hash],
      );
      if (rows.isEmpty || rows.first['revoked_at_ms'] != null) return null;
      final r = rows.first;
      if (touch) _touchDeviceBestEffort(r['device_id'] as String);
      return AuthPrincipal(
        deviceId: r['device_id'] as String,
        deviceName: r['device_name'] as String,
        platform: r['platform'] as String,
        viaCookie: false,
      );
    }

    final cookieHeader = req.headers['cookie'];
    if (cookieHeader == null || cookieHeader.isEmpty) return null;
    final token = _parseCookie(cookieHeader, sessionCookieName);
    if (token == null || token.isEmpty) return null;
    final sessionHash = PasswordHasher.sha256Hex(token);
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = db.db.select(
      '''
      SELECT s.device_id, s.expires_at_ms, d.device_name, d.platform, d.revoked_at_ms,
             (d.platform = 'web' AND s.user_agent <> ?) AS web_login
      FROM web_sessions s
      JOIN devices d ON d.device_id = s.device_id
      WHERE s.session_hash = ?
      ''',
      [_nativeVisitAgent, sessionHash],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    if ((r['expires_at_ms'] as int) < now || r['revoked_at_ms'] != null) {
      return null;
    }
    if (touch) _touchDeviceBestEffort(r['device_id'] as String);
    return AuthPrincipal(
      deviceId: r['device_id'] as String,
      deviceName: r['device_name'] as String,
      platform: r['platform'] as String,
      viaCookie: true,
      webLogin: r['web_login'] == 1,
      sessionHash: sessionHash,
    );
  }

  void _touchDeviceBestEffort(String deviceId) {
    try {
      db.db.execute(
        'UPDATE devices SET last_seen_ms = ? WHERE device_id = ? AND last_seen_ms < ?',
        [
          DateTime.now().millisecondsSinceEpoch,
          deviceId,
          DateTime.now().millisecondsSinceEpoch - 30000
        ],
      );
    } catch (_) {}
  }

  String buildSetCookieHeader(String sessionToken,
      {required bool isHttps, bool nativeVisit = false}) {
    final ttl = nativeVisit ? nativeVisitTtl : sessionTtl;
    final flags = <String>[
      '$sessionCookieName=$sessionToken',
      'Path=/',
      'HttpOnly',
      nativeVisit ? 'SameSite=Strict' : 'SameSite=Lax',
      'Max-Age=${ttl.inSeconds}',
      if (secureCookie || isHttps) 'Secure',
    ];
    return flags.join('; ');
  }

  String buildClearCookieHeader({required bool isHttps}) {
    final flags = <String>[
      '$sessionCookieName=',
      'Path=/',
      'HttpOnly',
      'SameSite=Lax',
      'Max-Age=0',
      if (secureCookie || isHttps) 'Secure',
    ];
    return flags.join('; ');
  }

  static String? _parseCookie(String header, String name) {
    for (final part in header.split(';')) {
      final idx = part.indexOf('=');
      if (idx <= 0) continue;
      final k = part.substring(0, idx).trim();
      if (k == name) return part.substring(idx + 1).trim();
    }
    return null;
  }
}
