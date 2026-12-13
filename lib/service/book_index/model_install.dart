import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

typedef _Artifact = ({String name, String url, int bytes, String hash});

enum LocalModel {
  bge(
    'BGE-small-zh-v1.5',
    'bge-small-zh-v1.5',
    '75c43b069aac4d136ba6bc1122f995fedcfd2781',
    24010842,
    '15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc',
    439125,
    '48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26',
  ),
  e5(
    'multilingual-E5-small',
    'multilingual-e5-small',
    '761b726dd34fb83930e26aab4e9ac3899aa1fa78',
    118308185,
    'f80102d3f2a1229f387d3c81909990d8945513e347b0eab049f7de3c6f98c193',
    17082730,
    '0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39',
  );

  const LocalModel(this.title, this._repo, this._revision, this._modelBytes,
      this._modelHash, this._tokenizerBytes, this._tokenizerHash);

  final String title;
  final String _repo, _revision, _modelHash, _tokenizerHash;
  final int _modelBytes, _tokenizerBytes;

  String get key => '$_repo-${_revision.substring(0, 8)}';
  int get dimensions => this == LocalModel.bge ? 512 : 384;
  int get bytes => _modelBytes + _tokenizerBytes;
  String get _base => 'https://huggingface.co/Xenova/$_repo/resolve/$_revision';
  String get modelUrl => '$_base/onnx/model_quantized.onnx';
  String get tokenizerUrl => '$_base/tokenizer.json';

  List<_Artifact> get _artifacts => [
        (
          name: 'model.onnx',
          url: modelUrl,
          bytes: _modelBytes,
          hash: _modelHash
        ),
        (
          name: 'tokenizer.json',
          url: tokenizerUrl,
          bytes: _tokenizerBytes,
          hash: _tokenizerHash
        ),
      ];
}

Future<String> _digest(String path) => Isolate.run(
    () async => (await sha256.bind(File(path).openRead()).first).toString());

class ModelInstall {
  ModelInstall({
    Future<Directory> Function() supportDirectory =
        getApplicationSupportDirectory,
    Connectivity? connectivity,
    Dio Function() client = Dio.new,
  })  : _supportDirectory = supportDirectory,
        _connectivity = connectivity ?? Connectivity(),
        _client = client;

  static final instance = ModelInstall();
  final Future<Directory> Function() _supportDirectory;
  final Connectivity _connectivity;
  final Dio Function() _client;
  final _busy = <LocalModel>{};
  final _verified = <String, (DateTime, DateTime)>{};

  Future<Directory> directory(LocalModel model) async => Directory(
      p.join((await _supportDirectory()).path, 'local_models', model.key));

  Future<bool> installed(LocalModel model) async {
    final dir = await directory(model);
    for (final item in model._artifacts) {
      final file = File(p.join(dir.path, item.name));
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size != item.bytes) {
        return false;
      }
      final stamp = (stat.modified, stat.changed);
      if (_verified[file.path] != stamp) {
        try {
          if (await _digest(file.path) != item.hash) return false;
        } on FileSystemException {
          return false;
        }
        _verified[file.path] = stamp;
      }
    }
    return true;
  }

  /// Bytes kept for resuming a paused download, excluding installed files.
  Future<int> downloadedBytes(LocalModel model) async {
    final path = (await directory(model)).path;
    var bytes = 0;
    for (final item in model._artifacts) {
      final stat = await File(p.join('$path.download', item.name)).stat();
      if (stat.type == FileSystemEntityType.file && stat.size <= item.bytes) {
        bytes += stat.size;
      }
    }
    return bytes;
  }

  Future<void> _exclusive(
      LocalModel model, Future<void> Function(Directory) run) async {
    if (!_busy.add(model)) throw StateError('Model installation in progress');
    try {
      await run(await directory(model));
    } finally {
      _busy.remove(model);
    }
  }

  Future<void> download(
    LocalModel model, {
    required CancelToken cancel,
    required void Function(int) progress,
    required bool wifiOnly,
  }) =>
      _exclusive(model, (dir) async {
        if (cancel.isCancelled) throw cancel.cancelError!;
        if (await installed(model)) {
          progress(model.bytes);
          return;
        }

        void requireWifi(List<ConnectivityResult> results) {
          if (!results.contains(ConnectivityResult.wifi) &&
              !cancel.isCancelled) {
            cancel.cancel('wifi');
          }
        }

        StreamSubscription<List<ConnectivityResult>>? monitor;
        try {
          if (wifiOnly) {
            monitor = _connectivity.onConnectivityChanged.listen(
              requireWifi,
              onError: (Object _) => requireWifi([]),
            );
          }
          final stage =
              await Directory('${dir.path}.download').create(recursive: true);
          var completed = 0;
          for (final item in model._artifacts) {
            final file = File(p.join(stage.path, item.name));
            for (var attempt = 0; attempt < 2; attempt++) {
              if (wifiOnly) {
                requireWifi(await _connectivity
                    .checkConnectivity()
                    .timeout(const Duration(seconds: 10)));
              }
              if (cancel.isCancelled) throw cancel.cancelError!;
              final client = _client();
              client.options
                ..connectTimeout = const Duration(seconds: 15)
                ..receiveTimeout = const Duration(seconds: 20);
              try {
                await _fetch(client, item, file, cancel,
                    (bytes) => progress(completed + bytes),
                    retry: attempt > 0);
                break;
              } on DioException catch (error) {
                if (cancel.isCancelled) throw cancel.cancelError!;
                if (attempt > 0 || !_retryable(error)) rethrow;
              } finally {
                client.close(force: true);
              }
            }
            completed += item.bytes;
          }
          if (cancel.isCancelled) throw cancel.cancelError!;
          await _publish(model, dir, stage);
        } finally {
          await monitor?.cancel();
        }
      });

  bool _retryable(DioException error) => switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.receiveTimeout ||
        DioExceptionType.connectionError =>
          true,
        DioExceptionType.badResponse => error.response?.statusCode == 403 ||
            (error.response?.statusCode ?? 0) >= 500,
        _ => false,
      };

  Future<void> _fetch(Dio client, _Artifact item, File file, CancelToken cancel,
      void Function(int) progress,
      {required bool retry}) async {
    var offset = await file.exists() ? await file.length() : 0;
    if (offset >= item.bytes) {
      if (offset == item.bytes && await _digest(file.path) == item.hash) {
        progress(offset);
        return;
      }
      await file.delete();
      offset = 0;
    }
    final response = await client.get<ResponseBody>(
      // Resolve a fresh CDN redirect on retry, retaining the pinned revision.
      retry ? '${item.url}?download=true' : item.url,
      cancelToken: cancel,
      options: Options(
        responseType: ResponseType.stream,
        receiveDataWhenStatusError: false,
        validateStatus: (status) => status == 200 || status == 206,
        headers: {
          HttpHeaders.acceptEncodingHeader: 'identity',
          if (offset > 0) HttpHeaders.rangeHeader: 'bytes=$offset-',
        },
      ),
    );
    if (response.statusCode == 206 &&
        response.headers.value(HttpHeaders.contentRangeHeader) !=
            'bytes $offset-${item.bytes - 1}/${item.bytes}') {
      throw const FormatException('Unexpected model byte range');
    }
    RandomAccessFile? output;
    final timeout = response.requestOptions.receiveTimeout!;
    try {
      // Dio starts its stream timer only after receiving the first chunk.
      // A server can flush headers and then stall before sending any bytes.
      await for (final chunk
          in response.data!.stream.timeout(timeout, onTimeout: (sink) {
        sink.addError(DioException.receiveTimeout(
          timeout: timeout,
          requestOptions: response.requestOptions,
        ));
        sink.close();
      })) {
        if (cancel.isCancelled) throw cancel.cancelError!;
        if (chunk.isEmpty) continue;
        if (output == null) {
          // Don't truncate a resumable partial file on a header-only 200.
          if (response.statusCode == 200) offset = 0;
          output = await file.open(
              mode: offset == 0 ? FileMode.write : FileMode.append);
        }
        if (offset + chunk.length > item.bytes) {
          throw const FormatException('Model file too large');
        }
        await output.writeFrom(chunk);
        offset += chunk.length;
        progress(offset);
      }
    } finally {
      await output?.close();
    }
    if (cancel.isCancelled) throw cancel.cancelError!;
    if (offset < item.bytes) throw const HttpException('Incomplete model file');
    if (await _digest(file.path) != item.hash) {
      await file.delete();
      throw const FormatException('Model checksum mismatch');
    }
  }

  Future<void> importFiles(LocalModel model, List<File> files) =>
      _exclusive(model, (dir) async {
        if (files.length != 2) {
          throw const FormatException('Expected two model files');
        }
        // Android file pickers can rename cached files. Identify by size, then hash.
        final sources = {for (final file in files) await file.length(): file};
        final stage = Directory('${dir.path}.import');
        await _delete(stage);
        await stage.create(recursive: true);
        try {
          for (final item in model._artifacts) {
            final source = sources[item.bytes];
            if (source == null) {
              throw const FormatException('Wrong model files');
            }
            final copy = await source.copy(p.join(stage.path, item.name));
            if (await _digest(copy.path) != item.hash) {
              throw const FormatException('Model checksum mismatch');
            }
          }
          await _publish(model, dir, stage);
          await _delete(Directory('${dir.path}.download'));
        } finally {
          await _delete(stage);
        }
      });

  Future<void> _publish(
      LocalModel model, Directory dir, Directory stage) async {
    if (await installed(model)) {
      await _delete(stage);
      return;
    }
    await _delete(dir);
    await stage.rename(dir.path);
  }

  Future<void> remove(LocalModel model) => _exclusive(model, (dir) async {
        for (final suffix in ['', '.download', '.import']) {
          await _delete(Directory('${dir.path}$suffix'));
        }
        for (final item in model._artifacts) {
          _verified.remove(p.join(dir.path, item.name));
        }
      });

  Future<void> _delete(Directory dir) async {
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}
