import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

typedef ComicPage = ({Uint8List bytes, String mimeType, String name});

class ComicPageMeta {
  const ComicPageMeta({
    required this.index,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
  });

  final int index;
  final String name;
  final String mimeType;
  final int sizeBytes;

  Map<String, dynamic> toJson(String bookKey) => {
        'index': index,
        'name': name,
        'mimeType': mimeType,
        'sizeBytes': sizeBytes,
        'url': '/api/comics/${Uri.encodeComponent(bookKey)}/page/$index',
      };
}

class _IndexedComic {
  const _IndexedComic({
    required this.headers,
    required this.metas,
  });

  final List<ZipFileHeader> headers;
  final List<ComicPageMeta> metas;
}

/// Safe, lazy, per-page CBZ archive reader matching Flutter's `ComicArchive`
/// natural page ordering and security filtering.
///
/// File handles are never held open between requests, and only the requested
/// single page entry is inflated from its `localHeaderOffset`.
class ComicArchiveService {
  ComicArchiveService({this.maxCachedManifests = 16});

  final int maxCachedManifests;
  final LinkedHashMap<String, _IndexedComic> _cache = LinkedHashMap();

  static final RegExp _imageExt =
      RegExp(r'\.(?:jpe?g|jfif|png|webp|gif|bmp)$', caseSensitive: false);
  static final RegExp _drivePrefix = RegExp(r'^[A-Za-z]:');
  static const int _maxCentralDirBytes = 32 << 20;
  static const int _maxPages = 100000;
  static const int _maxPageBytes = 32 << 20;

  List<ComicPageMeta> listPages({
    required String filePath,
    required String cacheKey,
  }) {
    return _getIndexed(filePath: filePath, cacheKey: cacheKey).metas;
  }

  final _pages = LinkedHashMap<String, ComicPage>();
  int _bytes = 0;
  Future<void> _pending = Future.value();

  /// Serial decoding keeps a thumbnail grid from inflating many large scans at
  /// once. Only path and ZIP entry cross the isolate boundary, never the queue.
  Future<ComicPage> readPage({
    required String filePath,
    required String cacheKey,
    required int index,
    String variant = 'original',
  }) async {
    final indexed = _getIndexed(filePath: filePath, cacheKey: cacheKey);
    RangeError.checkValidIndex(index, indexed.headers);
    final entry = indexed.headers[index];
    final id = '$cacheKey:$index:$variant';
    final job = _pending.then((_) async {
      final hit = _pages.remove(id);
      if (hit != null) return _pages[id] = hit;
      final page = await _load(filePath, entry, variant);
      _pages[id] = page;
      _bytes += page.bytes.length;
      while (_bytes > 24 << 20 || _pages.length > 128) {
        _bytes -= _pages.remove(_pages.keys.first)!.bytes.length;
      }
      return page;
    });
    _pending = job.then<void>((_) {}, onError: (Object _) {});
    return job;
  }

  static Future<ComicPage> _load(
          String path, ZipFileHeader entry, String variant) =>
      Isolate.run(() {
        try {
          final bytes = _readHeaderBytes(path, entry);
          final name = entry.filename;
          img.Decoder.defaultMaxPixels = 32000000;
          img.Decoder decoder = switch (bytes.first) {
            0xff => img.JpegDecoder(),
            0x89 => img.PngDecoder(),
            0x52 => img.WebPDecoder(),
            0x47 => img.GifDecoder(),
            0x42 => img.BmpDecoder(),
            _ => throw const FormatException('Unknown image format'),
          };
          final info = decoder.startDecode(bytes);
          if (info == null ||
              info.width <= 0 ||
              info.height <= 0 ||
              info.width > 32000000 ~/ info.height) {
            throw const FormatException('Invalid scan dimensions');
          }
          final scale = variant == 'thumb'
              ? 200 / max(info.width, info.height)
              : min(8192 / max(info.width, info.height),
                  sqrt(4000000 / (info.width * info.height)));
          if (variant == 'original' || (variant == 'display' && scale >= 1)) {
            return (bytes: bytes, mimeType: _mimeForFileName(name), name: name);
          }
          if (decoder is img.JpegDecoder && scale <= 0.5) {
            decoder = img.JpegDecoder(
                scale: scale <= 0.125
                    ? 8
                    : scale <= 0.25
                        ? 4
                        : 2)
              ..startDecode(bytes);
          }
          final image = decoder.decodeFrame(0);
          if (image == null) throw const FormatException('Corrupt image');
          final resized = img.copyResize(image,
              width: max(1, (info.width * min(1.0, scale)).floor()),
              height: max(1, (info.height * min(1.0, scale)).floor()),
              interpolation: img.Interpolation.average);
          return (
            bytes:
                img.encodeJpg(resized, quality: variant == 'thumb' ? 82 : 94),
            mimeType: 'image/jpeg',
            name: name
          );
        } catch (_) {
          throw const FormatException('Unreadable CBZ page');
        }
      });

  /// Extracts the first readable image from a CBZ file to serve as its cover.
  ({Uint8List bytes, String ext})? extractCover({
    required String filePath,
    required String cacheKey,
  }) {
    try {
      final indexed = _getIndexed(filePath: filePath, cacheKey: cacheKey);
      for (var i = 0; i < indexed.headers.length && i < 5; i++) {
        try {
          final bytes = _readHeaderBytes(filePath, indexed.headers[i]);
          if (bytes.isEmpty) continue;
          final ext = _detectImageExt(bytes, indexed.metas[i].name);
          if (ext != null) {
            return (bytes: bytes, ext: ext);
          }
        } catch (_) {
          // Skip a corrupt first image and try the next page.
        }
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  _IndexedComic _getIndexed({
    required String filePath,
    required String cacheKey,
  }) {
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _cache[cacheKey] = cached;
      return cached;
    }
    final parsed = _indexArchive(filePath);
    _cache[cacheKey] = parsed;
    while (_cache.length > maxCachedManifests) {
      _cache.remove(_cache.keys.first);
    }
    return parsed;
  }

  static _IndexedComic _indexArchive(String path) {
    if (!File(path).existsSync()) {
      throw FileSystemException('CBZ archive not found', path);
    }
    final input = InputFileStream(path);
    try {
      final directory = ZipDirectory();
      final headers = <ZipFileHeader>[];
      for (final entry
          in directory.headers(input, verify: true, files: false)) {
        if (directory.centralDirectorySize > _maxCentralDirBytes ||
            directory.totalCentralDirectoryEntries > _maxPages ||
            headers.length >= _maxPages) {
          throw const FormatException('CBZ directory too large');
        }
        final name = entry.filename.replaceAll('\\', '/');
        final rawParts = name.split('/');
        final parts = rawParts.where((part) => part != '.').toList();
        final mode = (entry.externalFileAttributes >> 16) & 0xf000;
        if (!_imageExt.hasMatch(name) ||
            name.contains('\x00') ||
            name.startsWith('/') ||
            _drivePrefix.hasMatch(name) ||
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
        headers.add(entry);
      }

      if (headers.isEmpty) {
        throw const FormatException('No readable images found in CBZ archive');
      }

      headers.sort((a, b) {
        final order = compareNatural(
          a.filename.toLowerCase(),
          b.filename.toLowerCase(),
        );
        if (order != 0) return order;
        final tie = a.filename.compareTo(b.filename);
        return tie != 0
            ? tie
            : a.localHeaderOffset.compareTo(b.localHeaderOffset);
      });

      final metas = <ComicPageMeta>[
        for (var i = 0; i < headers.length; i++)
          ComicPageMeta(
            index: i,
            name: headers[i].filename,
            mimeType: _mimeForFileName(headers[i].filename),
            sizeBytes: headers[i].uncompressedSize,
          ),
      ];
      return _IndexedComic(headers: headers, metas: metas);
    } finally {
      input.closeSync();
    }
  }

  static Uint8List _readHeaderBytes(String path, ZipFileHeader entry) {
    if (entry.localHeaderOffset < 0 ||
        entry.compressedSize <= 0 ||
        entry.compressedSize > _maxPageBytes ||
        entry.uncompressedSize <= 0 ||
        entry.uncompressedSize > _maxPageBytes ||
        (entry.generalPurposeBitFlag & 1) != 0) {
      throw const FormatException('Unsupported or oversized CBZ page entry');
    }
    final input = InputFileStream(path);
    try {
      input.position = entry.localHeaderOffset;
      final file = ZipFile(entry)
        ..read(input, verify: true)
        ..verify = true
        ..throwOnError = true;
      if ((file.flags & 1) != 0 ||
          (file.compressionMethod != CompressionType.none &&
              file.compressionMethod != CompressionType.deflate)) {
        throw const FormatException('Unsupported CBZ compression method');
      }
      return file.readBytes();
    } finally {
      input.closeSync();
    }
  }

  static String _mimeForFileName(String name) {
    switch (p.extension(name).toLowerCase()) {
      case '.jpg':
      case '.jpeg':
      case '.jfif':
        return 'image/jpeg';
      case '.png':
        return 'image/png';
      case '.webp':
        return 'image/webp';
      case '.gif':
        return 'image/gif';
      case '.bmp':
        return 'image/bmp';
      default:
        return 'application/octet-stream';
    }
  }

  static String? _detectImageExt(Uint8List bytes, String fileName) {
    if (bytes.length < 4) return null;
    if (bytes[0] == 0xff && bytes[1] == 0xd8) return '.jpg';
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4e &&
        bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46) {
      return '.webp';
    }
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) return '.gif';
    if (bytes[0] == 0x42 && bytes[1] == 0x4d) return '.bmp';
    final ext = p.extension(fileName).toLowerCase();
    return ext.isEmpty ? null : ext;
  }
}
