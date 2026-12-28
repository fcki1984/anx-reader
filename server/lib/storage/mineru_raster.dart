import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Native renders one 1920px page (or a strictly smaller crop). Rebuild a
/// bounded raster, dropping ancillary chunks, metadata and trailing bytes.
Future<Uint8List> mineruRaster(String value) =>
    Isolate.run(() => _raster(value));

Uint8List _raster(String value) {
  try {
    final bytes = base64Decode(value);
    if (bytes.length < 33 || bytes.length > 16 << 20)
      throw const FormatException();
    final header = ByteData.sublistView(bytes);
    if (header.getUint32(0) != 0x89504e47 ||
        header.getUint32(4) != 0x0d0a1a0a ||
        header.getUint32(8) != 13 ||
        header.getUint32(12) != 0x49484452 ||
        bytes[24] != 8 ||
        bytes[26] != 0 ||
        bytes[27] != 0 ||
        bytes[28] != 0 ||
        ![0, 2, 4, 6].contains(bytes[25])) throw const FormatException();
    final w = header.getUint32(16), h = header.getUint32(20);
    if (w < 1 || w > 1920 || h < 1 || h > 1920) throw const FormatException();
    // Reject animation and strip all non-raster chunks before decoding.
    final out = BytesBuilder(copy: false)
      ..add(Uint8List.sublistView(bytes, 0, 33));
    // Validate the decompressed byte count before an image decoder allocates
    // an unbounded inflate buffer. Flutter produces 8-bit, non-interlaced PNG.
    final channels = const {0: 1, 2: 3, 4: 2, 6: 4}[bytes[25]]!;
    final inflater = ZLibDecoder()
        .startChunkedConversion(_RasterLength(h * (1 + w * channels)));
    var offset = 33, chunks = 0;
    while (true) {
      if (++chunks > 4096) throw const FormatException();
      final size = header.getUint32(offset);
      final kind = header.getUint32(offset + 4);
      final next = offset + size + 12;
      if (next > bytes.length || kind == 0x6163544c || kind == 0x49484452)
        throw const FormatException();
      if (kind == 0x49444154) {
        inflater.addSlice(bytes, offset + 8, next - 4, false);
      }
      if (kind == 0x49444154 || kind == 0x49454e44)
        out.add(Uint8List.sublistView(bytes, offset, next));
      offset = next;
      if (kind == 0x49454e44) break;
    }
    inflater.close();
    final image = img.decodePng(out.takeBytes());
    if (image == null || image.width != w || image.height != h)
      throw const FormatException();
    return img.encodePng(image, level: 3);
  } on Object {
    throw const FormatException('Invalid page raster');
  }
}

class _RasterLength implements Sink<List<int>> {
  _RasterLength(this.remaining);
  int remaining;
  @override
  void add(List<int> data) {
    remaining -= data.length;
    if (remaining < 0) throw const FormatException();
  }

  @override
  void close() {
    if (remaining != 0) throw const FormatException();
  }
}
