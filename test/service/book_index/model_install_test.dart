import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Network implements Connectivity {
  final changes =
      StreamController<List<ConnectivityResult>>.broadcast(sync: true);
  var current = ConnectivityResult.wifi;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [current];

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => changes.stream;
}

class _Server implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  ResponseBody Function(RequestOptions) reply =
      (_) => ResponseBody.fromBytes([1, 2, 3], 200);

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    return reply(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  const bge = LocalModel.bge;
  late Directory support;
  late _Network network;
  late _Server server;
  late ModelInstall install;

  setUp(() async {
    support = await Directory.systemTemp.createTemp('anx_model_test_');
    network = _Network();
    server = _Server();
    install = ModelInstall(
      supportDirectory: () async => support,
      connectivity: network,
      client: () => Dio()..httpClientAdapter = server,
    );
  });

  tearDown(() async {
    expect(network.changes.hasListener, isFalse);
    await network.changes.close();
    await support.delete(recursive: true);
  });

  Future<void> start({bool wifiOnly = true, void Function(int)? progress}) =>
      install.download(bge,
          cancel: CancelToken(),
          progress: progress ?? (_) {},
          wifiOnly: wifiOnly);

  test('catalog pins both model files and keeps them outside book data',
      () async {
    expect(bge.bytes, 24449967);
    expect(LocalModel.e5.bytes, 135390915);
    for (final model in LocalModel.values) {
      expect(
          model.modelUrl,
          matches(
              RegExp(r'/resolve/[0-9a-f]{40}/onnx/model_quantized\.onnx$')));
      expect(
          model.tokenizerUrl,
          equals(model.modelUrl
              .replaceAll('onnx/model_quantized.onnx', 'tokenizer.json')));
      final path = (await install.directory(model)).path;
      expect(path, p.join(support.path, 'local_models', model.key));
      expect(await install.installed(model), isFalse);
    }
    expect(await support.list().toList(), isEmpty);
  });

  final wifiCancelled = throwsA(isA<DioException>()
      .having((e) => e.type, 'cancel', DioExceptionType.cancel)
      .having((e) => e.error, 'reason', 'wifi'));

  test('Wi-Fi only blocks mobile data before the first request', () async {
    network.current = ConnectivityResult.mobile;
    await expectLater(start(), wifiCancelled);
    expect(server.requests, isEmpty);
    await expectLater(start(wifiOnly: false), throwsA(isA<HttpException>()));
    expect(server.requests.single.uri.toString(), bge.modelUrl);
  });

  test('leaving Wi-Fi pauses and subsequent Range continues the same file',
      () async {
    await expectLater(start(progress: (_) {
      network.changes.add([ConnectivityResult.mobile]);
    }), wifiCancelled);
    expect(await install.downloadedBytes(bge), 3);
    expect(await install.installed(bge), isFalse);
    server.reply = (_) => ResponseBody.fromBytes([4, 5], 206,
        headers: {
          HttpHeaders.contentRangeHeader: ['bytes 3-24010841/24010842'],
        });
    final progress = <int>[];
    await expectLater(
        start(progress: progress.add), throwsA(isA<HttpException>()));
    expect(server.requests.last.headers[HttpHeaders.rangeHeader], 'bytes=3-');
    expect(progress.last, 5);
    expect(await install.downloadedBytes(bge), 5);
    await install.remove(bge);
    expect(await install.downloadedBytes(bge), 0);
  });

  test('wrong 206 range preserves the partial file, 200 replaces it', () async {
    await expectLater(start(), throwsA(isA<HttpException>()));
    server.reply = (_) => ResponseBody.fromBytes([4], 206,
        headers: {
          HttpHeaders.contentRangeHeader: ['bytes 0-24010841/24010842'],
        });
    await expectLater(start(), throwsFormatException);
    expect(await install.downloadedBytes(bge), 3);
    server.reply = (_) => ResponseBody.fromBytes([9], 200);
    await expectLater(start(), throwsA(isA<HttpException>()));
    expect(await install.downloadedBytes(bge), 1);
  });

  test('cancelled downloads preserve progress and block concurrent mutations',
      () async {
    final token = CancelToken();
    final first = install.download(bge,
        cancel: token, wifiOnly: false, progress: (_) => token.cancel());
    await expectLater(install.remove(bge), throwsStateError);
    await expectLater(install.importFiles(bge, []), throwsStateError);
    await expectLater(start(), throwsStateError);
    await expectLater(
        first,
        throwsA(isA<DioException>()
            .having((e) => e.type, 'cancel', DioExceptionType.cancel)));
    expect(await install.downloadedBytes(bge), 3);
    await install.remove(bge);
  });

  test('a corrupt file of the expected length is discarded before retry',
      () async {
    server.reply = (_) => ResponseBody.fromBytes(Uint8List(24010842), 200);
    await expectLater(start(), throwsFormatException);
    expect(await install.downloadedBytes(bge), 0);
    expect(await install.installed(bge), isFalse);
  });

  test('failed import preserves paused downloads and user files', () async {
    await expectLater(start(), throwsA(isA<HttpException>()));
    final source =
        await File(p.join(support.path, 'source')).writeAsString('invalid');
    await expectLater(
        install.importFiles(bge, [source]), throwsFormatException);
    await expectLater(
        install.importFiles(bge, [source, source]), throwsFormatException);
    expect(await install.downloadedBytes(bge), 3);
    expect(await install.installed(bge), isFalse);
    expect(await source.readAsString(), 'invalid');
  });

  // Optional offline smoke checks against the actual pinned weights. Keep the
  // binaries out of the repository and CI downloads.
  final fixtures = Platform.environment['ANX_TEST_MODELS'];
  if (fixtures == null) return;
  test('a stalled 200 preserves partial data for the next Range request',
      () async {
    final source = File(p.join(fixtures, 'bge', 'model.onnx'));
    final stage = Directory('${(await install.directory(bge)).path}.download');
    await stage.create(recursive: true);
    final partial = File(p.join(stage.path, 'model.onnx'));
    final prefix = await source.openRead(0, 4096).first;
    await partial.writeAsBytes(prefix);
    final stalled = StreamController<Uint8List>();
    addTearDown(stalled.close);
    server.reply = (request) {
      if (server.requests.length == 1) {
        request.receiveTimeout = const Duration(milliseconds: 100);
        return ResponseBody(stalled.stream, 200);
      }
      if (server.requests.length == 2) {
        expect(partial.readAsBytesSync(), prefix);
        expect(request.headers[HttpHeaders.rangeHeader], 'bytes=4096-');
        return ResponseBody(source.openRead(4096).cast<Uint8List>(), 206,
            headers: {
              HttpHeaders.contentRangeHeader: ['bytes 4096-24010841/24010842']
            });
      }
      final tokenizer = File(p.join(fixtures, 'bge', 'tokenizer.json'));
      return ResponseBody(tokenizer.openRead().cast<Uint8List>(), 200);
    };
    await start();
    expect(server.requests, hasLength(3));
    expect(await install.installed(bge), isTrue);
  });

  test('resume only the interrupted tokenizer, then publish the verified pair',
      () async {
    server.reply = (request) {
      final name =
          request.path == bge.modelUrl ? 'model.onnx' : 'tokenizer.json';
      final source = File(p.join(fixtures, 'bge', name));
      final size = source.lengthSync();
      final range = request.headers[HttpHeaders.rangeHeader] as String?;
      final start =
          range == null ? 0 : int.parse(range.substring(6, range.length - 1));
      return ResponseBody(
        source.openRead(start).cast<Uint8List>(),
        start == 0 ? 200 : 206,
        headers: {
          if (start > 0)
            HttpHeaders.contentRangeHeader: ['bytes $start-${size - 1}/$size'],
        },
      );
    };
    await expectLater(start(progress: (bytes) {
      if (bytes > 24010842) network.changes.add([ConnectivityResult.mobile]);
    }), wifiCancelled);
    final partial = await install.downloadedBytes(bge);
    expect(partial, inExclusiveRange(24010842, bge.bytes));
    expect(await install.installed(bge), isFalse);
    final progress = <int>[];
    await start(progress: progress.add);
    expect(progress.last, bge.bytes);
    expect(server.requests.map((r) => r.path),
        [bge.modelUrl, bge.tokenizerUrl, bge.tokenizerUrl]);
    expect(server.requests.last.headers[HttpHeaders.rangeHeader],
        'bytes=${partial - 24010842}-');
    expect(await install.installed(bge), isTrue);
    expect(await install.downloadedBytes(bge), 0);
  });
  for (final model in LocalModel.values) {
    test('verified ${model.name} import, corruption detection and deletion',
        () async {
      final source = p.join(fixtures, model.name);
      final files = [
        File(p.join(source, 'tokenizer.json')),
        File(p.join(source, 'model.onnx'))
      ];
      await install.importFiles(model, files);
      expect(await install.installed(model), isTrue);
      await expectLater(install.importFiles(model, [files.first, files.first]),
          throwsFormatException);
      expect(await install.installed(model), isTrue);
      final tokenizer =
          File(p.join((await install.directory(model)).path, 'tokenizer.json'));
      final bytes = await tokenizer.readAsBytes();
      bytes[0] ^= 0xff;
      await tokenizer.writeAsBytes(bytes);
      expect(await install.installed(model), isFalse);
      await install.remove(model);
      expect(await tokenizer.exists(), isFalse);
      expect(await files.first.exists(), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
