import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:onnxruntime_v2/onnxruntime_v2.dart';
import 'package:path/path.dart' as p;

import 'local_tokenizer.dart';
import 'model_install.dart';

/// One worker per active book job. Native objects never leave the worker.
class LocalEncoder {
  LocalEncoder(this.model, this.directory);
  final LocalModel model;
  final Directory directory;
  final _events = ReceivePort();
  late final _messages = StreamIterator<dynamic>(_events);
  SendPort? _worker;

  Future<dynamic> _next() async {
    if (!await _messages.moveNext() || _messages.current == null) {
      throw StateError('Encoder stopped');
    }
    final result = _messages.current;
    if (result is String || result is List<String?>)
      throw StateError(result.toString());
    return result;
  }

  Future<List<List<double>>> encode(List<String> texts,
      {bool query = false}) async {
    if (_worker == null) {
      await Isolate.spawn(
          _serve, (_events.sendPort, directory.path, model == LocalModel.e5),
          onExit: _events.sendPort, onError: _events.sendPort);
      _worker = await _next() as SendPort;
    }
    _worker!.send((texts, query));
    return await _next() as List<List<double>>;
  }

  void close() {
    _worker?.send(null);
    _events.close();
    _messages.cancel();
  }

  static Future<void> _serve((SendPort, String, bool) args) async {
    final (reply, path, e5) = args;
    final requests = ReceivePort();
    reply.send(requests.sendPort);
    OrtSession? session;
    OrtSessionOptions? options;
    try {
      final json =
          jsonDecode(File(p.join(path, 'tokenizer.json')).readAsStringSync());
      final tokenizer = LocalTokenizer.fromJson(json, isE5: e5);
      OrtEnv.instance.init();
      options = OrtSessionOptions()
        ..setIntraOpNumThreads(2)
        ..setInterOpNumThreads(1);
      final file = File(p.join(path, 'model.onnx'));
      // Windows CreateSession expects a wide path. The Dart wrapper passes UTF-8.
      session = Platform.isWindows
          ? OrtSession.fromBuffer(file.readAsBytesSync(), options)
          : OrtSession.fromFile(file, options);
      await for (final request in requests) {
        if (request == null) break;
        final (texts, query) = request as (List<String>, bool);
        reply.send(<List<double>>[
          for (final text in texts)
            _embed(session, tokenizer.encode(text, query: query), e5),
        ]);
      }
    } catch (error) {
      reply.send(error.toString());
    } finally {
      requests.close();
      session?.release();
      options?.release();
      if (options != null) OrtEnv.instance.release();
    }
  }

  static List<double> _embed(
      OrtSession session, List<List<int>> chunks, bool e5) {
    final sum = Float64List((e5 ? LocalModel.e5 : LocalModel.bge).dimensions);
    for (final ids in chunks) {
      final inputs = <String, OrtValue>{};
      final run = OrtRunOptions();
      List<OrtValue?> outputs = [];
      try {
        for (final name in session.inputNames) {
          final data = switch (name) {
            'input_ids' => Int64List.fromList(ids),
            'attention_mask' => Int64List(ids.length)
              ..fillRange(0, ids.length, 1),
            'token_type_ids' => Int64List(ids.length),
            _ => throw UnsupportedError(name)
          };
          inputs[name] =
              OrtValueTensor.createTensorWithDataList(data, [1, ids.length]);
        }
        outputs = session.run(run, inputs, ['last_hidden_state']);
        final tokens = (outputs.single!.value as List).single as List;
        final count = e5 ? tokens.length : 1;
        for (int i = 0; i < count; i++) {
          final vector = tokens[i] as List;
          if (vector.length != sum.length)
            throw const FormatException('Unexpected hidden size');
          for (int j = 0; j < vector.length; j++) {
            sum[j] += (vector[j] as double) / count;
          }
        }
      } finally {
        for (final tensor in outputs) {
          tensor?.release();
        }
        for (final tensor in inputs.values) {
          tensor.release();
        }
        run.release();
      }
    }
    final norm = sqrt(sum.fold<double>(0, (n, v) => n + v * v));
    if (!norm.isFinite || norm == 0)
      throw const FormatException('Invalid embedding');
    return [for (final v in sum) v / norm];
  }
}
