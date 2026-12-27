import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/auth/auth_service.dart';
import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/events/event_bus.dart';
import 'package:anx_cloud_server/routes/api_helpers.dart';
import 'package:anx_cloud_server/routes/library_routes.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/library_gc.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  test('clear during a streaming vector upload wins before registration',
      () async {
    final root = await Directory.systemTemp.createTemp('vector-clear-');
    addTearDown(() => root.delete(recursive: true));
    final db = CloudDatabase.open(root.path);
    final bus = CloudEventBus();
    addTearDown(bus.close);
    final routes =
        LibraryRoutes(db: db, blobStore: BlobStore(root.path), eventBus: bus)
            .router;
    final endpoint = Uri.parse('http://127.0.0.1/api/assets/vector');
    final base = 'v1_${'a' * 32}_test';
    Future<Response> post(String extension, Object body) async {
      final device = extension == 'deleted' ? 'b' : 'a';
      return routes(Request('POST', endpoint, body: body, headers: {
        'x-filename': '$base.$extension'
      }, context: {
        principalContextKey: AuthPrincipal(
            deviceId: device,
            deviceName: device,
            platform: 'linux',
            viaCookie: false)
      }));
    }

    final paused = Completer<void>();
    final proceed = Completer<void>();
    Stream<List<int>> chunks() async* {
      yield [1, 2];
      paused.complete();
      await proceed.future;
      yield [3, 4];
    }

    try {
      final pending = post('bin', chunks());
      await paused.future.timeout(const Duration(seconds: 5));
      final clear = await post('deleted', 'new-clear');
      proceed.complete();
      expect(clear.statusCode, 201);
      final seq = db.latestSeq;
      final blocked = await pending;
      expect(blocked.statusCode, 409);
      expect(
          jsonDecode(await blocked.readAsString())['error'], 'vector_cleared');
      expect(db.latestSeq, seq);
      expect(db.db.select('SELECT name FROM assets_registry').single['name'],
          '$base.deleted');
      expect(db.db.select('SELECT * FROM blobs'), hasLength(1));
      expect((await post('bin', 'late retry')).statusCode, 409);
      expect(db.latestSeq, seq);
    } finally {
      if (!proceed.isCompleted) proceed.complete();
      db.close();
    }
    final gc = await LibraryGc.run(root.path);
    expect(gc['candidates'], isEmpty);
    expect(Directory(BlobStore(root.path).tmpRoot).listSync(), isEmpty);
  });
}
