import 'dart:io';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('confirmed device names, failed rename and revoked access', () async {
    final (container, meter, device, peer) = await openCloudShelf();
    final sync = container.read(syncProvider.notifier);
    Future<String> remoteName() async => (await peer.listDevices())
        .singleWhere((d) => d.deviceId == device.deviceId)
        .deviceName;
    await sync.listKnownDevices(requireOnline: true);
    expect(await sync.getLocalDeviceName(), 'daily');
    await peer.renameDevice(device.deviceId, 'Web rename');
    await sync.listKnownDevices(requireOnline: true);
    expect(await sync.getLocalDeviceName(), 'Web rename');
    await sync.setLocalDeviceName('  Phone A   ');
    expect(await remoteName(), 'Phone A');
    expect(await sync.getLocalDeviceName(), 'Phone A');
    meter.reset();
    for (final name in [' ', 'x' * 81]) {
      await expectLater(sync.setLocalDeviceName(name), throwsFormatException);
    }
    expect(meter.requests, isEmpty);
    meter.offline = true;
    meter.disconnect();
    await expectLater(
        sync.setLocalDeviceName('Unconfirmed'), throwsA(anything));
    await expectLater(
        sync.listKnownDevices(requireOnline: true), throwsA(anything));
    expect(await sync.getLocalDeviceName(), 'Phone A');
    expect(await remoteName(), 'Phone A');
    meter.offline = false;
    await sync.setLocalDeviceName('Retry');
    expect(await remoteName(), 'Retry');
    await peer.revokeDevice(device.deviceId);
    await expectLater(sync.setLocalDeviceName('Lost access'),
        throwsA(isA<CloudAuthRevokedException>()));
    expect(container.read(cloudAuthRevokedProvider), true);
    expect(await sync.getLocalDeviceName(), 'Retry');
    expect(await LibraryWorkspace.deviceName(LibraryWorkspace.scope!), 'Retry');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
