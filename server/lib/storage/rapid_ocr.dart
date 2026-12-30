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
  RapidOcr(String dataDir)
      : _package = File(p.join(dataDir, 'models', 'rapidocr-1.4.4.whl'));
  final File _package;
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
      await _worker(model: valid ? _package : null);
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

  Future<List<OcrLine>> recognize(Uint8List ppm, {int threads = 1}) async {
    if (!const {1, 2, 4}.contains(threads)) {
      throw ArgumentError.value(threads, 'threads', 'Use 1, 2 or 4.');
    }
    final output = await _worker(model: _package, ppm: ppm, threads: threads);
    Rect bounds(List box) => Rect.fromLTRB(box[0], box[1], box[2], box[3]);
    return (jsonDecode(output) as List)
        .map((line) => OcrLine(
              text: line['text'],
              box: bounds(line['box']),
              charBoxes:
                  (line['charBoxes'] as List).cast<List>().map(bounds).toList(),
            ))
        .toList();
  }

  Future<String> _worker({File? model, Uint8List? ppm, int threads = 1}) async {
    final env = Platform.environment;
    final path = p.join(
        p.dirname(env['ANX_LOCAL_WORKER'] ?? 'tool/semantic_search.py'),
        'rapid_ocr.py');
    final process = await Process.start(
        env['ANX_LOCAL_PYTHON'] ?? 'python3',
        [
          '-B',
          path,
          if (model != null) model.path,
          if (ppm != null) '$threads',
          if (ppm != null) 'read',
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
    final timeout = Timer(
        const Duration(seconds: 90), () => process.kill(ProcessSignal.sigkill));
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
