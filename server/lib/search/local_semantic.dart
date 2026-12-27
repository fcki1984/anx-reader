import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

/// Operator-supplied local model. No remote embedding endpoint, downloads,
/// persisted vectors or process shared between libraries.
class LocalSemantic {
  LocalSemantic(
      {required this.model, required this.directory, required this.script});
  static LocalSemantic? configured() {
    final env = Platform.environment;
    final id = env['ANX_LOCAL_ENCODER'],
        dir = env['ANX_LOCAL_MODEL_DIR'],
        worker = env['ANX_LOCAL_WORKER'];
    if (!['bge', 'e5'].contains(id) ||
        dir == null ||
        worker == null ||
        !File(worker).existsSync() ||
        !File('$dir/model.onnx').existsSync() ||
        !File('$dir/tokenizer.json').existsSync()) return null;
    return LocalSemantic(model: id!, directory: dir, script: worker);
  }

  final String model, directory, script;
  Process? _process;
  StreamIterator<String>? _out;
  Future<void> _tail = Future.value();
  Timer? _expiry;
  bool _closed = false;
  String? _identity;
  void _stop() {
    _expiry?.cancel();
    _process?.kill();
    _process = null;
    _identity = null;
    unawaited(_out?.cancel());
    _out = null;
  }

  void dispose() {
    _closed = true;
    _stop();
  }

  Future<List<int>> query(
      String library, String book, List<String> passages, String term,
      {Future<void>? abort}) async {
    if (passages.isEmpty) return [];
    final wait = _tail;
    final done = Completer<void>();
    _tail = done.future;
    var cancelled = false;
    var active = false;
    unawaited(abort?.then((_) {
      cancelled = true;
      if (active) _stop();
    }));
    await wait;
    if (cancelled) {
      done.complete();
      throw StateError('Semantic search cancelled');
    }
    active = true;
    _expiry?.cancel();
    try {
      if (_closed) throw StateError('Library closed');
      if (_process == null) {
        final process = await Process.start(
            Platform.environment['ANX_LOCAL_PYTHON'] ?? 'python3',
            ['-u', script, model, directory],
            includeParentEnvironment: false,
            environment: {
              for (final k in const [
                'PATH',
                'PYTHONPATH',
                'SYSTEMROOT',
                'SystemRoot',
                'TEMP',
                'TMP',
                'TMPDIR'
              ])
                if (Platform.environment[k] != null)
                  k: Platform.environment[k]!,
              'PYTHONUTF8': '1',
              'TOKENIZERS_PARALLELISM': 'false',
              'OPENBLAS_NUM_THREADS': '1'
            });
        unawaited(process.stdin.done.catchError((Object _) {}));
        if (_closed || cancelled) {
          process.kill();
          throw StateError('Library closed');
        }
        _process = process;
        unawaited(process.stderr.drain<void>());
        _out = StreamIterator(process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter()));
      }
      final identity = sha256
          .convert(utf8.encode(jsonEncode([library, book, passages])))
          .toString();
      final input = _process!.stdin;
      input.writeln(jsonEncode({
        'identity': identity,
        'query': term,
        if (_identity != identity) 'passages': passages
      }));
      final output = _out!;
      await input.flush();
      if (cancelled ||
          !await output.moveNext().timeout(const Duration(minutes: 4)) ||
          cancelled) {
        throw StateError('Encoder stopped');
      }
      final ids = List<int>.from(jsonDecode(output.current) as List);
      if (ids.any((i) => i < 0 || i >= passages.length))
        throw const FormatException('Unknown passage');
      _identity = identity;
      _expiry = Timer(const Duration(minutes: 5), _stop);
      return ids;
    } catch (_) {
      _stop();
      rethrow;
    } finally {
      active = false;
      done.complete();
    }
  }
}
