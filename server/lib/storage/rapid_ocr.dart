import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_sync_core/pdf_ocr_geometry.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// Optional, server-local RapidOCR. Installing the Apache-2.0 models is an
/// explicit operation. No book, raster, credential or local path goes to PyPI.
class RapidOcr {
  RapidOcr(String dataDir,
      {this.script, this.pageTimeout = const Duration(seconds: 90)})
      : _package = File(p.join(dataDir, 'models', 'rapidocr-1.4.4.whl'));
  final File _package;
  final String? script;
  final Duration pageTimeout;
  static const _url = 'https://files.pythonhosted.org/packages/ba/12/'
      '1e5497183bdbe782dbb91bad1d0d2297dba4d2831b2652657f7517bfc6df/'
      'rapidocr_onnxruntime-1.4.4-py3-none-any.whl';
  static const _size = 14915192;
  static const _hash =
      '971d7d5f223a7a808662229df1ef69893809d8457d834e6373d3854bc1782cbf';
  static const description = {
    'name': 'rapid',
    'label': 'RapidOCR · 云库本机',
    'scope': _hash,
  };

  Future<bool> get installed => _package.exists();

  Future<bool> verified() async {
    try {
      return await _package.length() == _size &&
          (await sha256.bind(_package.openRead()).first).toString() == _hash;
    } on FileSystemException {
      return false;
    }
  }

  Future<Map<String, dynamic>> status() async {
    final installed = await _package.exists();
    final valid = installed && await verified();
    var available = false;
    try {
      if (!valid || _batch?.ready != true) {
        await _worker(model: valid ? _package : null);
      }
      available = true;
    } on Object {/* No runtime or unsupported graph. */}
    return {
      'version': '1.4.4',
      'size': _size,
      'installed': installed,
      'valid': valid,
      'available': available,
    };
  }

  Future<void> install({http.Client? client}) async {
    if (await verified()) return;
    await _worker(); // Check dependencies before any download.
    final httpClient = client ?? http.Client();
    Directory? stage;
    const timeout = Duration(seconds: 45);
    try {
      await _package.parent.create(recursive: true);
      stage = await _package.parent.createTemp('rapidocr-');
      final file = File(p.join(stage.path, 'package.whl'));
      final request = http.Request('GET', Uri.parse(_url))
        ..followRedirects = false;
      final response = await httpClient.send(request).timeout(timeout);
      if (response.statusCode != 200) throw const FormatException();
      var count = 0;
      final output = await file.open(mode: FileMode.write);
      try {
        await for (final chunk in response.stream.timeout(timeout)) {
          count += chunk.length;
          if (count > _size) throw const FormatException();
          await output.writeFrom(chunk);
        }
      } finally {
        await output.close();
      }
      if (count != _size ||
          (await sha256.bind(file.openRead()).first).toString() != _hash) {
        throw const FormatException();
      }
      await _worker(model: file);
      await file.rename(_package.path);
    } finally {
      if (client == null) httpClient.close();
      if (stage != null && await stage.exists())
        await stage.delete(recursive: true);
    }
  }

  Future<void> remove() async {
    if (await _package.exists()) await _package.delete();
  }

  // PdfRoutes serializes OCR requests. A revision identifies exactly one
  // committed step in a server-owned job, including its book and edition.
  _Batch? _batch;
  String? _revision;
  Timer? _idle;
  Future<void>? _closing;
  bool _closed = false;

  Future<void> close() {
    _closed = true;
    return release();
  }

  Future<void> release({String? revision}) async {
    if (revision != null && revision != _revision) return;
    _idle?.cancel();
    _revision = null;
    final worker = _batch;
    _batch = null;
    if (worker != null) _closing = worker.close();
    await _closing;
  }

  Future<void> pageDone(String? revision, String? next) async {
    if (_batch == null) return;
    if (revision != _revision || next == null) return release();
    _revision = next;
    // The browser pauses by not requesting another page. After a slow
    // connection, resume from the saved job with a fresh process.
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 3), release);
  }

  Future<List<OcrLine>> recognize(Uint8List ppm,
      {int threads = 1, String? batchRevision}) async {
    if (!const {1, 2, 4}.contains(threads)) {
      throw ArgumentError.value(threads, 'threads', 'Use 1, 2 or 4.');
    }
    _idle?.cancel();
    if (batchRevision == null ||
        _revision != batchRevision ||
        _batch?.threads != threads ||
        _batch?.exited == true) {
      await release();
    }
    if (batchRevision == null) {
      return _lines(jsonDecode(
          await _worker(model: _package, ppm: ppm, threads: threads)));
    }
    if (_closed) throw StateError('RapidOCR closed');
    _revision = batchRevision;
    final batch = _batch ??= _Batch(
        await _start(model: _package, threads: threads, mode: 'batch'),
        threads);
    try {
      if (_closed) throw StateError('RapidOCR closed');
      return await batch.read(ppm).timeout(pageTimeout);
    } catch (_) {
      await release();
      rethrow;
    }
  }

  static List<OcrLine> _lines(dynamic lines) {
    Rect bounds(List box) {
      if (box.length != 4 ||
          box.any((v) => v is! num || !v.isFinite || v < 0 || v > 1) ||
          box[0] > box[2] ||
          box[1] > box[3]) {
        throw const FormatException();
      }
      return Rect.fromLTRB(box[0], box[1], box[2], box[3]);
    }

    if (lines is! List || lines.length > 1000) throw const FormatException();
    return lines
        .map((line) => OcrLine(
              text: line['text'],
              box: bounds(line['box']),
              charBoxes:
                  (line['charBoxes'] as List).cast<List>().map(bounds).toList(),
            ))
        .toList();
  }

  Future<Process> _start({File? model, int threads = 1, String? mode}) {
    final env = Platform.environment;
    final path = script ??
        p.join(p.dirname(env['ANX_LOCAL_WORKER'] ?? 'tool/semantic_search.py'),
            'rapid_ocr.py');
    return Process.start(
        env['ANX_LOCAL_PYTHON'] ?? 'python3',
        [
          '-B',
          path,
          if (model != null) model.path,
          if (mode != null) '$threads',
          if (mode != null) mode,
        ],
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
            if (env[k] != null) k: env[k]!,
          'PYTHONUTF8': '1',
          'OPENBLAS_NUM_THREADS': '1',
          'OMP_NUM_THREADS': '1',
        });
  }

  Future<String> _worker({File? model, Uint8List? ppm, int threads = 1}) async {
    final process = await _start(
        model: model, threads: threads, mode: ppm == null ? null : 'read');
    final timeout =
        Timer(pageTimeout, () => process.kill(ProcessSignal.sigkill));
    try {
      final result = BytesBuilder(copy: false);
      final read = process.stdout.forEach((chunk) {
        if (result.length + chunk.length > 4 << 20) {
          process.kill(ProcessSignal.sigkill);
          throw const FormatException();
        }
        result.add(chunk);
      });
      if (ppm != null) process.stdin.add(ppm);
      await Future.wait([
        read,
        process.stderr.drain<void>(),
        process.stdin.close().then<void>((_) {})
      ]);
      if (await process.exitCode != 0) throw const FormatException();
      return utf8.decode(result.takeBytes());
    } finally {
      timeout.cancel();
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }
}

/// Only one page may be in flight. Never let a late or duplicate response
/// become another page's text, or buffer an unbounded line while awaiting LF.
class _Batch {
  _Batch(this.process, this.threads)
      : _output = StreamIterator(process.stdout) {
    process.exitCode.then((_) => exited = true);
    process.stderr.drain<void>().ignore();
    // A worker exiting while idle can close its pipe before the next flush.
    process.stdin.done.ignore();
  }

  final Process process;
  final int threads;
  final StreamIterator<List<int>> _output;
  Future<void>? _flushing;
  bool exited = false;
  int _sequence = 0;
  bool get ready => !exited && _sequence > 0;

  Future<List<OcrLine>> read(Uint8List ppm) async {
    process.stdin.add(ppm);
    await (_flushing = process.stdin.flush());
    final bytes = BytesBuilder(copy: false);
    while (await _output.moveNext()) {
      final chunk = _output.current;
      if (bytes.length + chunk.length > 4 << 20) throw const FormatException();
      bytes.add(chunk);
      final newline = chunk.indexOf(10);
      if (newline < 0) continue;
      if (newline != chunk.length - 1) throw const FormatException();
      final reply = jsonDecode(utf8.decode(bytes.takeBytes()));
      _sequence++;
      if (reply is! List ||
          reply.length != 2 ||
          reply.first is! int ||
          reply.first != _sequence) {
        throw const FormatException();
      }
      return RapidOcr._lines(reply.last);
    }
    throw const FormatException();
  }

  Future<void> close() async {
    process.kill(ProcessSignal.sigkill);
    await _output.cancel();
    await process.exitCode;
    // Timeout may have interrupted a full pipe. Closing an IOSink before
    // flush completes throws and would mask the error on subsequent pages.
    try {
      await _flushing;
    } on IOException {
      // The killed reader closed the pipe.
    }
    process.stdin.close().ignore();
  }
}
