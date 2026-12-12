import 'dart:io';

import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a server that sends only headers cannot hold a model download open',
      () async {
    final dir = await Directory.systemTemp.createTemp('reader_download_');
    addTearDown(() => dir.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close(force: true);
    });
    final requests = <Uri>[];
    server.listen((request) async {
      requests.add(request.uri);
      request.response.contentLength = 24010842;
      final socket = await request.response.detachSocket();
      sockets.add(socket);
      await socket.flush();
    });
    final installer = ModelInstall(
      supportDirectory: () async => dir,
      client: () => Dio()
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (request, handler) {
            request.path = request.uri
                .replace(
                    scheme: 'http',
                    host: server.address.address,
                    port: server.port)
                .toString();
            request.receiveTimeout = const Duration(milliseconds: 150);
            handler.next(request);
          },
        )),
    );
    final token = CancelToken();
    addTearDown(token.cancel);
    final download = installer.download(LocalModel.bge,
        cancel: token, wifiOnly: false, progress: (_) {});
    await expectLater(
        download.timeout(const Duration(seconds: 3)),
        throwsA(isA<DioException>()
            .having((e) => e.type, 'kind', DioExceptionType.receiveTimeout)));
    expect(requests, hasLength(2));
    expect(requests.last.queryParameters['download'], 'true');
    expect(await installer.downloadedBytes(LocalModel.bge), 0);
  });
}
