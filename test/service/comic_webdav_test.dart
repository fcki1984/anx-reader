import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('stream verification honors conditional GET and opt-out on the wire',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await http.close(force: true);
      HttpOverrides.global = old;
    });
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    final client = WebdavClient(
        url: 'http://127.0.0.1:${http.port}',
        username: 'test',
        password: 'test');
    prefs.setSyncInfo(SyncProtocol.webdav, client.config);
    prefs.saveWebdavStatus(true);
    final calls = <String>[];
    final bytes = List<int>.generate(65536, (i) => i % 256);
    const remote = 'anx/data/file/阅读 01.cbz';
    http.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      if (request.method == 'OPTIONS') {
        response.headers.set('DAV', '1, 2');
      } else {
        calls.add(request.method);
        expect(request.uri.pathSegments.last, '阅读 01.cbz');
        final match = request.headers.value('if-match');
        if (match == '"old"') {
          response.statusCode = 412;
        } else {
          expect(match, '"current"');
          response.add(bytes);
          await response.flush();
          response.add(bytes);
        }
      }
      await response.close();
    });
    await expectLater(client.bookSha256(remote, eTag: '"current"'),
        throwsA(isA<DioException>()));
    expect(calls, isEmpty);
    prefs.syncComicFiles = true;
    expect(await client.bookSha256(remote, eTag: '"current"'),
        sha256.convert([...bytes, ...bytes]).toString());
    await expectLater(
        client.bookSha256(remote, eTag: '"old"'),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'code', 412)));
    expect(calls, ['GET', 'GET']);
  });

  test('WebDAV blocks CBZ before requests and stops retries on opt-out',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dir = await Directory.systemTemp.createTemp('anx_comic_dav_');
    addTearDown(() async {
      await http.close(force: true);
      HttpOverrides.global = old;
      await dir.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    final client = WebdavClient(
        url: 'http://127.0.0.1:${http.port}',
        username: 'test',
        password: 'test');
    prefs.setSyncInfo(SyncProtocol.webdav, client.config);
    prefs.saveWebdavStatus(true);
    const remote = 'anx/data/file/comic.CbZ';
    final file = File('${dir.path}/comic.CbZ');
    await file.writeAsBytes([1, 2]);
    final calls = <String>[];
    http.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      if (request.method == 'OPTIONS') {
        response.headers.set('DAV', '1, 2');
      } else if (request.method == 'MKCOL') {
        response.statusCode = 405;
      } else {
        calls.add(request.method);
        if (request.method == 'PUT') {
          expect(request.headers.value('if-none-match'), '*');
          response.statusCode = 503;
        } else {
          response.add([5, 6]);
        }
      }
      await response.close();
      if (request.method == 'PUT') {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        prefs.syncComicFiles = false;
      }
    });
    final cancelled = throwsA(isA<DioException>()
        .having((e) => e.type, 'type', DioExceptionType.cancel));
    await expectLater(client.uploadFile(file.path, remote), cancelled);
    await expectLater(client.downloadFile(remote, file.path), cancelled);
    await expectLater(client.readBytes(remote), cancelled);
    await expectLater(
        client.writeBytes(remote, await file.readAsBytes()), cancelled);
    expect(calls, isEmpty);
    expect(await file.readAsBytes(), [1, 2]);

    prefs.syncComicFiles = true;
    await expectLater(client.uploadFile(file.path, remote), cancelled);
    expect(calls, ['PUT']);
    expect(prefs.syncComicFiles, isFalse);
    await expectLater(
        client.downloadFile(remote, '${file.path}.part'), cancelled);
    expect(calls, ['PUT']);

    prefs.syncComicFiles = true;
    await expectLater(
      client.downloadFile(remote, '${file.path}.part',
          onProgress: (_, __) => prefs.syncComicFiles = false),
      cancelled,
    );
    expect(calls, ['PUT', 'GET']);
    expect(await file.readAsBytes(), [1, 2]);
  });
}
