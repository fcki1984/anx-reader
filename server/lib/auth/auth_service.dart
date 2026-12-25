import 'dart:convert';
import 'dart:io';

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
    this.sessionHash,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final bool viaCookie;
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
  static const Duration sessionTtl = Duration(days: 30);
  static const int maxFailedAttempts = 5;
  static const Duration lockoutWindow = Duration(minutes: 5);
  static const _uuid = Uuid();

  final Map<String, List<int>> _failedAttemptsByIp = {};

  String get authFilePath => p.join(dataDir, 'auth.json');

  bool get isPasswordConfigured {
    if (db.getMeta('auth_hash').isNotEmpty) return true;
    return File(authFilePath).existsSync();
  }

  String? _loadPasswordHash() {
    final fromFile = File(authFilePath);
    if (fromFile.existsSync()) {
      try {
        final decoded = jsonDecode(fromFile.readAsStringSync()) as Map;
        final hash = decoded['passwordHash'] as String?;
        if (hash != null && hash.isNotEmpty) return hash;
      } catch (_) {}
    }
    final fromMeta = db.getMeta('auth_hash');
    return fromMeta.isEmpty ? null : fromMeta;
  }

  Future<void> setMasterPassword(String password) async {
    if (password.length < 8) {
      throw ArgumentError('Password must be at least 8 characters');
    }
    final hash = PasswordHasher.hashPassword(password);
    final file = File(authFilePath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(
      jsonEncode({
        'passwordHash': hash,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      }),
    );
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['600', file.path]);
    }
    await db.writeTxn(() {
      db.setMeta('auth_hash', hash);
    });
  }

  void _checkRateLimit(String clientIp) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - lockoutWindow.inMilliseconds;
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

  bool verifyMasterPassword(String password, {required String clientIp}) {
    _checkRateLimit(clientIp);
    final encoded = _loadPasswordHash();
    if (encoded == null) return false;
    final ok = PasswordHasher.verifyPassword(password, encoded);
    if (ok) {
      _clearFailures(clientIp);
    } else {
      _recordFailure(clientIp);
    }
    return ok;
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
    });

    return (deviceId: deviceId, token: token);
  }

  /// Creates a Web HttpOnly Cookie session backed by a revocable web device row.
  Future<({String deviceId, String sessionToken})> createWebSession({
    required String deviceName,
    required String userAgent,
  }) async {
    final deviceId =
        'web_${_uuid.v4().replaceAll('-', '').substring(0, 12)}';
    final sessionToken = PasswordHasher.randomToken(bytes: 32, prefix: 'anx_web_');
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
        [sessionHash, deviceId, userAgent, now, expires],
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
      FROM devices
      ORDER BY revoked_at_ms IS NOT NULL ASC, last_seen_ms DESC
      ''',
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

  AuthPrincipal? authenticateRequest(Request req) {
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
      _touchDeviceBestEffort(r['device_id'] as String);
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
      SELECT s.device_id, s.expires_at_ms, d.device_name, d.platform, d.revoked_at_ms
      FROM web_sessions s
      JOIN devices d ON d.device_id = s.device_id
      WHERE s.session_hash = ?
      ''',
      [sessionHash],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    if ((r['expires_at_ms'] as int) < now || r['revoked_at_ms'] != null) {
      return null;
    }
    _touchDeviceBestEffort(r['device_id'] as String);
    return AuthPrincipal(
      deviceId: r['device_id'] as String,
      deviceName: r['device_name'] as String,
      platform: r['platform'] as String,
      viaCookie: true,
      sessionHash: sessionHash,
    );
  }

  void _touchDeviceBestEffort(String deviceId) {
    try {
      db.db.execute(
        'UPDATE devices SET last_seen_ms = ? WHERE device_id = ?',
        [DateTime.now().millisecondsSinceEpoch, deviceId],
      );
    } catch (_) {}
  }

  String buildSetCookieHeader(String sessionToken, {required bool isHttps}) {
    final flags = <String>[
      '$sessionCookieName=$sessionToken',
      'Path=/',
      'HttpOnly',
      'SameSite=Lax',
      'Max-Age=${sessionTtl.inSeconds}',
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
