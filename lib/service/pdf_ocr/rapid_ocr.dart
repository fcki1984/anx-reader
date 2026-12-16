import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:onnxruntime_v2/onnxruntime_v2.dart';
// The pinned plugin exposes OrtEnv.ortApiPtr but does not export its FFI types.
// ignore: implementation_imports
import 'package:onnxruntime_v2/src/bindings/onnxruntime_bindings_generated.dart'
    as ort;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ocr_types.dart';

part 'rapid_models.dart';
part 'rapid_inference.dart';

enum RapidModelStatus { missing, updateAvailable, current }

/// RapidOCR PP-OCRv4 for upright scanned pages. Only [install] uses the network.
/// Own one instance per reader and dispose it when the reader closes.
class RapidOcr {
  RapidOcr({
    Future<Directory> Function() supportDirectory =
        getApplicationSupportDirectory,
    http.Client Function() client = http.Client.new,
  })  : _supportDirectory = supportDirectory,
        _client = client;

  final Future<Directory> Function() _supportDirectory;
  final http.Client Function() _client;
  static const version = '1.4.4';
  Future<Directory> get _directory async => Directory(p.join(
      (await _supportDirectory()).path, 'local_models', 'rapidocr-$version'));

  // Two readers can request the same shared installation concurrently.
  static final _installs = <String, Future<void>>{};

  Future<void> install({void Function(double)? onProgress}) async {
    if (_closed) throw StateError('OCR disposed');
    final dir = await _directory;
    await _installs.putIfAbsent(dir.path, () async {
      try {
        if (!await _verified(dir)) {
          await _download(dir, _client(), onProgress);
        }
      } finally {
        _installs.remove(dir.path);
      }
    });
    onProgress?.call(1);
  }

  Future<bool> isInstalled() async => _verified(await _directory);

  // The supported model version and SHA-256 digests ship with the application.
  // Never run an unverified "latest" package from a registry.
  Future<RapidModelStatus> checkForUpdate() async {
    if (await isInstalled()) return RapidModelStatus.current;
    return await _modelDirectories().isEmpty
        ? RapidModelStatus.missing
        : RapidModelStatus.updateAvailable;
  }

  Stream<Directory> _modelDirectories() async* {
    final parent = (await _directory).parent;
    if (!await parent.exists()) return;
    await for (final entity in parent.list(followLinks: false)) {
      if (entity is Directory &&
          RegExp(r'^rapidocr-\d+\.\d+\.\d+$')
              .hasMatch(p.basename(entity.path))) {
        yield entity;
      }
    }
  }

  Future<void> deleteModels() async {
    final dir = await _directory;
    await _installs[dir.path];
    await for (final model in _modelDirectories()) {
      await model.delete(recursive: true);
    }
  }

  ReceivePort? _events;
  StreamIterator<dynamic>? _messages;
  SendPort? _worker;
  Future<void> _queued = Future.value();
  bool _closed = false;

  /// Serialize pages, including requests that arrive during initialization.
  Future<List<OcrLine>> recognize(Uint8List png) {
    if (_closed) return Future.error(StateError('OCR disposed'));
    final task = _queued.then((_) => _recognize(png));
    _queued = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  Future<dynamic> _next() async {
    final messages = _messages!;
    if (!await messages.moveNext() || messages.current == null) {
      throw StateError('OCR worker exited');
    }
    final result = messages.current;
    if (result is String || result is List<String?>) {
      throw StateError(result.toString());
    }
    return result;
  }

  Future<List<OcrLine>> _recognize(Uint8List png) async {
    try {
      if (_worker == null) {
        final directory = await _directory;
        final port = _events = ReceivePort();
        _messages = StreamIterator(port);
        await Isolate.spawn(_serve, (port.sendPort, directory.path),
            onExit: port.sendPort, onError: port.sendPort);
        _worker = await _next() as SendPort;
      }
      _worker!.send(TransferableTypedData.fromList([png]));
      return await _next() as List<OcrLine>;
    } catch (_) {
      await _stop();
      rethrow;
    }
  }

  Future<void> _stop() async {
    _worker?.send(null);
    _worker = null;
    _events?.close();
    await _messages?.cancel();
    _events = null;
    _messages = null;
  }

  Future<void> dispose() {
    if (_closed) return _queued;
    _closed = true;
    return _queued = _queued.then((_) async {
      if (_worker != null) {
        _worker!.send(null);
        _worker = null;
        // The exit event follows the worker's native session cleanup.
        await _messages!.moveNext();
      }
      await _stop();
    });
  }

  static Future<void> _serve((SendPort, String) args) async {
    final (reply, path) = args;
    final requests = ReceivePort();
    OrtSession? detector, recognizer;
    OrtSessionOptions? options;
    try {
      final detectionModel = _readModel(path, _det);
      OrtEnv.instance.init();
      options = OrtSessionOptions()
        ..setIntraOpNumThreads(2)
        ..setInterOpNumThreads(1);
      // The Windows CreateSession path is UTF-16, unlike the plugin wrapper.
      detector = OrtSession.fromBuffer(detectionModel, options);
      recognizer = OrtSession.fromBuffer(_readModel(path, _rec), options);
      final keys = [
        '',
        ...recognizer.getMetadatas('character').split('\n'),
        ' '
      ];
      reply.send(requests.sendPort);
      await for (final request in requests) {
        if (request == null) break;
        final png =
            (request as TransferableTypedData).materialize().asUint8List();
        reply.send(_readPage(png, detector, recognizer, keys));
      }
    } catch (error) {
      reply.send(error.toString());
    } finally {
      requests.close();
      detector?.release();
      recognizer?.release();
      options?.release();
      if (options != null) OrtEnv.instance.release();
    }
  }
}
