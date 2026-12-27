import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('clearing an index fences stale uploads and stale single-book restores',
      () async {
    final (_, meter, first, second) = await openCloudShelf();
    final a = VectorCloud(first, allowed: (_) async => true);
    final b = VectorCloud(second, allowed: (_) async => true);
    final data = Uint8List.fromList([1, 2, 3, 4]);
    final index = CloudIndex.forBook('a' * 32, LocalModel.bge, data.length);
    final other = CloudIndex.forBook('b' * 32, LocalModel.bge, data.length);
    Future<List<String>> names() async => [
          for (final item in await second.listAssets('vector')) item.name,
        ];

    await a.refresh();
    expect(await b.publish(index, data), true);
    expect(await b.publish(other, data), true);
    await b.remove(index);
    meter.reset();
    expect(await a.publish(index, data), false);
    expect(meter.requests, isNot(contains('POST /api/assets/vector')));
    expect(await names(), unorderedEquals([index.markerName, other.assetName]));

    // A user can still explicitly confirm a single-book restore.
    await a.refresh();
    expect(await a.publish(index, data, restore: true), true);
    expect(await names(), unorderedEquals([index.assetName, other.assetName]));
    expect(await second.downloadAsset('vector', index.assetName), data);

    Future<void> clearBeforeCommit({required bool restore}) async {
      final posted = Completer<void>();
      final unblock = Completer<void>();
      meter.reset();
      meter.beforeRequest = (path) async {
        if (meter.requests.last != 'POST /api/assets/vector') return;
        meter.beforeRequest = null;
        posted.complete();
        await unblock.future;
      };
      final writing = a.publish(index, data, restore: restore);
      try {
        await posted.future.timeout(const Duration(seconds: 10));
        if (!restore) expect(await b.publish(index, data), true);
        await b.remove(index);
      } finally {
        unblock.complete();
      }
      expect(await writing, false);
      expect(
          await names(), unorderedEquals([index.markerName, other.assetName]));
      expect(await second.downloadAsset('vector', index.assetName), isNull);
    }

    // Another device clears after A's last refresh but before the POST lands.
    await second.deleteAsset('vector', index.assetName);
    await a.refresh();
    await b.refresh();
    await clearBeforeCommit(restore: false);
    await a.refresh();
    await clearBeforeCommit(restore: true);
    await a.refresh();
    expect(await a.publish(index, data, restore: true), true);
    expect(await names(), unorderedEquals([index.assetName, other.assetName]));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
