import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:anx_sync_core/cover_format.dart';
import 'package:image/image.dart' as img;

typedef _Thumbnail = ({Uint8List bytes, String mimeType});

/// Per-library, content-addressed derivatives. Never register these as blobs
/// or include them in a library backup. Decode at most one large cover at once.
class CoverThumbnails {
  static const version = 'shelf480-v1';
  final _entries = LinkedHashMap<String, _Thumbnail>();
  int _bytes = 0;
  Future<void> _pending = Future.value();

  Future<_Thumbnail> get(File file, String sha) {
    final job = _pending.then((_) async {
      final hit = _entries.remove(sha);
      if (hit != null) return _entries[sha] = hit;
      final thumb = await _decode(file.path);
      _entries[sha] = thumb;
      _bytes += thumb.bytes.length;
      while (_entries.length > 256 || _bytes > 12 << 20) {
        _bytes -= _entries.remove(_entries.keys.first)!.bytes.length;
      }
      return thumb;
    });
    _pending = job.then<void>((_) {}, onError: (Object _) {});
    return job;
  }

  static Future<_Thumbnail> _decode(String path) => Isolate.run(() {
    try {
      final file = File(path);
      if (file.lengthSync() > 32 << 20) throw const FormatException();
      final bytes = file.readAsBytesSync();
      // Vector covers scale in the browser. Serve small ones only, under
      // the same sandbox and MIME restrictions as the original artwork.
      if (bytes.length <= 256 << 10 && hasSvgRoot(bytes)) {
        return (bytes: bytes, mimeType: 'image/svg+xml');
      }
      img.Decoder.defaultMaxPixels = 32000000;
      img.Decoder decoder = switch (bytes.first) {
        0xff => img.JpegDecoder(),
        0x89 => img.PngDecoder(),
        0x52 => img.WebPDecoder(),
        0x47 => img.GifDecoder(),
        0x42 => img.BmpDecoder(),
        _ => throw const FormatException(),
      };
      final info = decoder.startDecode(bytes);
      if (info == null ||
          info.width <= 0 ||
          info.height <= 0 ||
          info.width > 32000000 ~/ info.height) {
        throw const FormatException();
      }
      final longSide = max(info.width, info.height);
      if (decoder is img.JpegDecoder && longSide >= 960) {
        decoder = img.JpegDecoder(
          scale: longSide >= 3840
              ? 8
              : longSide >= 1920
              ? 4
              : 2,
        )..startDecode(bytes);
      }
      final frame = decoder.decodeFrame(0);
      if (frame == null) throw const FormatException();
      final rotated = (frame.exif.imageIfd.orientation ?? 1) >= 5;
      final scale = min(1.0, 480 / longSide);
      final width = max(1, (info.width * scale).round());
      final height = max(1, (info.height * scale).round());
      final image =
          img.copyResize(
              frame,
              width: rotated ? height : width,
              height: rotated ? width : height,
              interpolation: img.Interpolation.average,
            )
            ..exif = img.ExifData()
            ..iccProfile = null;
      final jpeg = img.encodeJpg(
        image,
        quality: 84,
        chroma: img.JpegChroma.yuv420,
      );
      return (bytes: jpeg, mimeType: 'image/jpeg');
    } catch (_) {
      throw const FormatException('Unreadable cover');
    }
  });
}
