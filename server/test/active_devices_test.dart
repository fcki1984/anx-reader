import 'dart:io';

import 'package:anx_cloud_server/auth/auth_service.dart';
import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  test('list only valid web sessions and unrevoked native devices', () async {
    final dir = Directory.systemTemp.createTempSync('anx_active_devices_');
    final db = CloudDatabase.open(dir.path);
    addTearDown(() {
      db.close();
      dir.deleteSync(recursive: true);
    });
    final auth = AuthService(db: db, dataDir: dir.path);
    final active = await auth.createWebSession(
      deviceName: 'active',
      userAgent: 'test',
    );
    final expired = await auth.createWebSession(
      deviceName: 'expired',
      userAgent: 'test',
    );
    final missing = await auth.createWebSession(
      deviceName: 'missing',
      userAgent: 'test',
    );
    final offline = await auth.issueDeviceToken(
      deviceName: 'offline',
      platform: 'android',
    );
    final revoked = await auth.issueDeviceToken(
      deviceName: 'revoked',
      platform: 'windows',
    );
    await auth.revokeDevice(revoked.deviceId);
    db.db.execute('UPDATE web_sessions SET expires_at_ms=0 WHERE device_id=?', [
      expired.deviceId,
    ]);
    db.db.execute('DELETE FROM web_sessions WHERE device_id=?', [
      missing.deviceId,
    ]);
    db.db.execute('UPDATE devices SET last_seen_ms=1 WHERE device_id=?', [
      offline.deviceId,
    ]);
    List<String> names() =>
        auth.listDevices().map((row) => row['deviceName'] as String).toList();
    AuthPrincipal? web(String token) => auth.authenticateRequest(
      Request(
        'GET',
        Uri.parse('http://localhost/api/auth/me'),
        headers: {'cookie': '${AuthService.sessionCookieName}=$token'},
      ),
      touch: false,
    );
    expect(names(), ['active', 'offline']);
    expect(web(expired.sessionToken), isNull);
    expect(web(missing.sessionToken), isNull);
    expect(web(active.sessionToken)?.deviceId, active.deviceId);
    await auth.revokeDevice(active.deviceId);
    expect(names(), ['offline']);
    expect(web(active.sessionToken), isNull);
    expect(db.db.select('SELECT * FROM devices'), hasLength(5));
  });
}
