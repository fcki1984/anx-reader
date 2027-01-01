import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Operator-supplied local model. No remote embedding endpoint, downloads,
/// shared state or process shared between libraries.
class LocalSemantic {
  LocalSemantic(
      {required this.model, required this.directory, required this.script});
  final String model, directory, script;
  Process? _process;
  StreamIterator<String>? _out;
  Future<void> _tail = Future.value();
  Timer? _expiry;
  bool _closed = false;
  void _stop() {
    _expiry?.cancel();
    _process?.kill();
    _process = null;
    unawaited(_out?.cancel());
    _out = null;
  }

  void dispose() {
    _closed = true;
    _stop();
  }

  /// Send only this batch over the local pipe. The reader and indexer
  /// share one CPU worker, with the same cancellation and idle timeout.
  Future<List<Uint8List>> encode(List<String> texts,
      {bool query = false, Future<void>? abort}) async {
    final raw = await _request(
        {'encode': texts, 'asQuery': query, 'progress': true},
        abort: abort);
    final width = model == 'bge' ? 512 : 384;
    if (raw.length != texts.length)
      throw const FormatException('Invalid batch size');
    return [for (final item in raw) _vector(item as String, width)];
  }

  static Uint8List _vector(String value, int width) {
    final bytes = base64Decode(value);
    if (bytes.length != width * 4)
      throw const FormatException('Invalid vector width');
    final norm =
        Float32List.sublistView(bytes).fold<double>(0, (n, x) => n + x * x);
    if (!norm.isFinite || (norm - 1).abs() > .001)
      throw const FormatException('Invalid embedding');
    return bytes;
  }

  Future<List<dynamic>> _request(Map<String, dynamic> payload,
      {Future<void>? abort}) async {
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
      final input = _process!.stdin;
      input.writeln(jsonEncode(payload));
      final output = _out!;
      await input.flush();
      // A long query may span many model windows. Limit stalled work,
      // not the total duration of a request that is still making progress.
      do {
        if (cancelled ||
            !await output.moveNext().timeout(const Duration(minutes: 4)) ||
            cancelled) {
          throw StateError('Encoder stopped');
        }
      } while (output.current == 'progress');
      final result = jsonDecode(output.current) as List;
      _expiry = Timer(const Duration(minutes: 5), _stop);
      return result;
    } catch (_) {
      _stop();
      rethrow;
    } finally {
      active = false;
      done.complete();
    }
  }
}
