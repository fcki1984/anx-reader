import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:image/image.dart' as img;

abstract interface class ComicPages {
  int get length;
  Future<Uint8List> page(int index);
  Future<void> close();
}

/// A CBZ directory. File handles live only for the duration of a background
/// operation. Page bytes and decoded images are never cached by the archive.
class ComicArchive implements ComicPages {
  ComicArchive._(this._path, this._pages)
      : names = List.unmodifiable(_pages.map((entry) => entry.filename));

  final String _path;
  final List<ZipFileHeader> _pages;
  final List<String> names;
  @override
  int get length => names.length;
  bool _closed = false;
  Future<void> _pending = Future.value();

  static Future<ComicArchive> open(String path) async {
    final entries = await Isolate.run(() => _index(path));
    return ComicArchive._(path, entries);
  }

  /// Keep page numbers stable even if an individual image is corrupt.
  /// Only one page at a time is inflated during fast scrolling.
  @override
  Future<Uint8List> page(int index) async {
    RangeError.checkValidIndex(index, names);
    if (_closed) throw StateError('Comic archive is closed');
    final task = _pending.then((_) {
      if (_closed) throw StateError('Comic archive is closed');
      return _load(_path, _pages[index]);
    });
    _pending = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  // Capture only the requested header, never the entire directory or queue.
  static Future<Uint8List> _load(String path, ZipFileHeader entry) =>
      Isolate.run(() => _read(path, entry, thumbnail: false));

  @override
  Future<void> close() {
    _closed = true;
    return _pending;
  }

  /// A JPEG thumbnail of the first image which actually decodes.
  static Future<Uint8List> cover(String path) => Isolate.run(() {
        for (final entry in _index(path)) {
          try {
            return _read(path, entry, thumbnail: true);
          } on FormatException {
            // A bad scan does not invalidate the remaining pages.
          }
        }
        throw const FormatException('No readable images in CBZ');
      });
}

final _extension =
    RegExp(r'\.(?:jpe?g|jfif|png|webp|gif|bmp)$', caseSensitive: false);

List<ZipFileHeader> _index(String path) {
  final input = InputFileStream(path);
  try {
    final directory = ZipDirectory();
    final pages = <ZipFileHeader>[];
    // files:false prevents the header from retaining a lazy reader and its
    // file handle. Local file headers and compressed bytes are read on demand.
    for (final entry in directory.headers(input, verify: true, files: false)) {
      if (directory.centralDirectorySize > 32 << 20 ||
          directory.totalCentralDirectoryEntries > 100000 ||
          pages.length >= 100000) {
        throw const FormatException('CBZ directory too large');
      }
      final name = entry.filename.replaceAll('\\', '/');
      final rawParts = name.split('/');
      final parts = rawParts.where((part) => part != '.');
      final mode = (entry.externalFileAttributes >> 16) & 0xf000;
      if (!_extension.hasMatch(name) ||
          name.contains('\x00') ||
          name.startsWith('/') ||
          RegExp(r'^[A-Za-z]:').hasMatch(name) ||
          rawParts.any((part) => part == '..') ||
          parts.any((part) =>
              part.isEmpty ||
              part.startsWith('.') ||
              part.toLowerCase() == '__macosx') ||
          (mode != 0 && mode != 0x8000) ||
          (entry.externalFileAttributes & 0x12) != 0) {
        continue;
      }
      entry.filename = parts.join('/');
      entry.extraField = null;
      entry.fileComment = '';
      pages.add(entry);
    }
    if (pages.isEmpty) throw const FormatException('No images in CBZ');
    pages.sort((a, b) {
      final order =
          compareNatural(a.filename.toLowerCase(), b.filename.toLowerCase());
      if (order != 0) return order;
      final tie = a.filename.compareTo(b.filename);
      return tie != 0
          ? tie
          : a.localHeaderOffset.compareTo(b.localHeaderOffset);
    });
    return pages;
  } finally {
    input.closeSync();
  }
}

const _pageLimit = 32 << 20;
const _pixelLimit = 32 * 1000 * 1000;

Uint8List _read(String path, ZipFileHeader entry, {required bool thumbnail}) {
  if (entry.localHeaderOffset < 0 ||
      entry.compressedSize <= 0 ||
      entry.compressedSize > _pageLimit ||
      entry.uncompressedSize <= 0 ||
      entry.uncompressedSize > _pageLimit ||
      entry.generalPurposeBitFlag & 1 != 0) {
    throw const FormatException('Unsupported CBZ page');
  }
  final input = InputFileStream(path);
  try {
    input.position = entry.localHeaderOffset;
    final file = ZipFile(entry)
      ..read(input, verify: true)
      ..verify = true
      ..throwOnError = true;
    if (file.flags & 1 != 0 ||
        (file.compressionMethod != CompressionType.none &&
            file.compressionMethod != CompressionType.deflate)) {
      throw const FormatException('Unsupported CBZ compression');
    }
    final bytes = file.readBytes();
    // Check dimensions without rasterizing a second copy of every reader page.
    img.Decoder.defaultMaxPixels = _pixelLimit;
    img.Decoder decoder = switch (bytes.first) {
      0xff => img.JpegDecoder(),
      0x89 => img.PngDecoder(),
      0x52 => img.WebPDecoder(),
      0x47 => img.GifDecoder(),
      0x42 => img.BmpDecoder(),
      _ => throw const FormatException('Unknown CBZ image'),
    };
    final info = decoder.startDecode(bytes);
    if (info == null ||
        info.width <= 0 ||
        info.height <= 0 ||
        info.width > _pixelLimit ~/ info.height) {
      throw const FormatException('Invalid CBZ image dimensions');
    }
    if (!thumbnail) return bytes;

    // Downsample JPEGs at decode time, preserving enough detail for a cover.
    const maxSide = 800;
    final side = max(info.width, info.height);
    if (decoder is img.JpegDecoder && side >= 2 * maxSide) {
      final scale = side >= 8 * maxSide
          ? 8
          : side >= 4 * maxSide
              ? 4
              : 2;
      decoder = img.JpegDecoder(scale: scale)..startDecode(bytes);
    }
    final frame = decoder.decodeFrame(0);
    if (frame == null) throw const FormatException('Unreadable CBZ cover');
    final image =
        frame.exif.imageIfd.hasOrientation ? img.bakeOrientation(frame) : frame;
    final ratio = min(1.0, maxSide / max(image.width, image.height));
    final cover = ratio == 1
        ? image
        : img.copyResize(image,
            width: max(1, (image.width * ratio).round()),
            height: max(1, (image.height * ratio).round()),
            interpolation: img.Interpolation.average);
    return img.encodeJpg(cover, quality: 85);
  } on FormatException {
    rethrow;
  } catch (error) {
    throw FormatException('Unreadable CBZ page: $error');
  } finally {
    input.closeSync();
  }
}
