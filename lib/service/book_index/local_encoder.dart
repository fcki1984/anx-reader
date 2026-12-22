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

/// Native objects never leave the worker. Requests from concurrent searches
/// and an index build share the same session and must read replies in order.
class LocalEncoder {
  LocalEncoder(this.model, this.directory);
  final LocalModel model;
  final Directory directory;
  final _events = ReceivePort();
  late final _messages = StreamIterator<dynamic>(_events);
  SendPort? _worker;
  Future<void> _tail = Future.value();
  final _stopped = Completer<void>();
  bool _closed = false;
  static int _live = 0;
  static int get liveWorkers => _live;
  Future<void> get stopped => _stopped.future;

  Future<dynamic> _next() async {
    if (!await _messages.moveNext()) throw StateError('Encoder stopped');
    final result = _messages.current;
    if (result is TimeoutException) throw result;
    if (result is String || result is List<String?>) {
      throw StateError(result.toString());
    }
    return result;
  }

  Future<void> _start() async {
    final exit = ReceivePort();
    try {
      await Isolate.spawn(
          _serve, (_events.sendPort, directory.path, model == LocalModel.e5),
          onExit: exit.sendPort, onError: _events.sendPort);
    } catch (_) {
      exit.close();
      rethrow;
    }
    _live++;
    unawaited(exit.first.then((_) {
      _live--;
      _events.close();
      _stopped.complete();
    }));
    _worker = await _next() as SendPort;
  }

  Future<List<List<double>>> encode(List<String> texts,
      {bool query = false, DateTime? deadline}) {
    if (_closed) return Future.error(StateError('Encoder closed'));
    final result = _tail.then((_) async {
      _checkTime(deadline);
      if (_worker == null) await _start();
      _worker!.send((texts, query, deadline));
      return await _next() as List<List<double>>;
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_tail.then((_) {
      if (_worker == null) {
        _events.close();
        if (!_stopped.isCompleted) _stopped.complete();
      } else {
        _worker!.send(null);
      }
    }));
  }

  static void _checkTime(DateTime? deadline) {
    if (deadline != null && !DateTime.now().isBefore(deadline)) {
      throw TimeoutException('Local query expired');
    }
  }

  static Future<void> _serve((SendPort, String, bool) args) async {
    final (reply, path, e5) = args;
    final requests = ReceivePort();
    reply.send(requests.sendPort);
    OrtSession? session;
    OrtSessionOptions? options;
    LocalTokenizer? tokenizer;
    try {
      await for (final request in requests) {
        if (request == null) break;
        final (texts, query, deadline) =
            request as (List<String>, bool, DateTime?);
        try {
          _checkTime(deadline);
          if (tokenizer == null) {
            final json = jsonDecode(
                File(p.join(path, 'tokenizer.json')).readAsStringSync());
            _checkTime(deadline);
            tokenizer = LocalTokenizer.fromJson(json, isE5: e5);
          }
          _checkTime(deadline);
          if (session == null) {
            OrtEnv.instance.init();
            options = OrtSessionOptions()
              ..setIntraOpNumThreads(2)
              ..setInterOpNumThreads(1);
            final file = File(p.join(path, 'model.onnx'));
            // Windows CreateSession expects a wide path. The Dart wrapper passes UTF-8.
            session = Platform.isWindows
                ? OrtSession.fromBuffer(file.readAsBytesSync(), options)
                : OrtSession.fromFile(file, options);
          }
          _checkTime(deadline);
          reply.send(<List<double>>[
            for (final text in texts)
              _embed(
                  session, tokenizer.encode(text, query: query), e5, deadline),
          ]);
        } on TimeoutException catch (error) {
          // A timed-out query must never cancel a reader's index build.
          reply.send(error);
        }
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
      OrtSession session, List<List<int>> chunks, bool e5, DateTime? deadline) {
    final sum = Float64List((e5 ? LocalModel.e5 : LocalModel.bge).dimensions);
    for (final ids in chunks) {
      _checkTime(deadline);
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
