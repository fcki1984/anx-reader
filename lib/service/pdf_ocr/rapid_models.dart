part of 'rapid_ocr.dart';

// Upstream Apache-2.0 models, distributed by RapidOCR. Read only the two
// pinned ONNX entries from the wheel as ZIP data. No Python code is executed.
const _url = 'https://files.pythonhosted.org/packages/ba/12/'
    '1e5497183bdbe782dbb91bad1d0d2297dba4d2831b2652657f7517bfc6df/'
    'rapidocr_onnxruntime-1.4.4-py3-none-any.whl';
const _size = 14915192;
const _digest =
    '971d7d5f223a7a808662229df1ef69893809d8457d834e6373d3854bc1782cbf';
const _det = 'ch_PP-OCRv4_det_infer.onnx';
const _rec = 'ch_PP-OCRv4_rec_infer.onnx';
const _artifacts = {
  _det: (
    4745517,
    'd2a7720d45a54257208b1e13e36a8479894cb74155a5efe29462512d42f49da9'
  ),
  _rec: (
    10857958,
    '48fc40f24f6d2a207a2b1091d3437eb3cc3eb6b676dc3ef9c37384005483683b'
  ),
};

Uint8List _readModel(String dir, String name) {
  final file = File(p.join(dir, name));
  final (size, hash) = _artifacts[name]!;
  if (file.lengthSync() == size) {
    final bytes = file.readAsBytesSync();
    if (sha256.convert(bytes).toString() == hash) return bytes;
  }
  throw const FormatException('Invalid OCR model checksum');
}

Future<bool> _verified(Directory dir) => Isolate.run(() {
      try {
        for (final name in _artifacts.keys) {
          _readModel(dir.path, name);
        }
        return true;
      } on FileSystemException {
        return false;
      } on FormatException {
        return false;
      }
    });

Future<void> _download(
    Directory dir, http.Client client, void Function(double)? progress) async {
  const timeout = Duration(seconds: 30);
  Directory? stage;
  try {
    await dir.parent.create(recursive: true);
    stage = await dir.parent.createTemp('rapidocr-');
    final response = await client
        .send(http.Request('GET', Uri.parse(_url)))
        .timeout(timeout);
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    final file = File(p.join(stage.path, 'rapidocr.whl'));
    final output = await file.open(mode: FileMode.write);
    var received = 0;
    try {
      await for (final chunk in response.stream.timeout(timeout)) {
        received += chunk.length;
        if (received > _size) {
          throw const FormatException('Oversized OCR package');
        }
        await output.writeFrom(chunk);
        progress?.call(received / _size * .95);
      }
    } finally {
      await output.close();
    }
    if (received != _size) {
      throw const FormatException('Incomplete OCR package');
    }
    await _extract(file);
    if (!await _verified(stage)) {
      throw const FormatException('Invalid OCR models');
    }
    if (await _verified(dir)) return;
    if (await dir.exists()) await dir.delete(recursive: true);
    await stage.rename(dir.path);
  } finally {
    client.close();
    if (stage != null && await stage.exists()) {
      await stage.delete(recursive: true);
    }
  }
}

Future<void> _extract(File file) => Isolate.run(() {
      final bytes = file.readAsBytesSync();
      if (sha256.convert(bytes).toString() != _digest) {
        throw const FormatException('Invalid OCR package checksum');
      }
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final name in _artifacts.keys) {
        final entry = archive.findFile('rapidocr_onnxruntime/models/$name')!;
        File(p.join(file.parent.path, name)).writeAsBytesSync(entry.content);
      }
      file.deleteSync();
    });
