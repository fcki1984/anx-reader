import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

({int width, int height}) comicDisplaySize(int width, int height) {
  final scale = min(1.0, _displayScale(width, height));
  return (
    width: max(1, (width * scale).floor()),
    height: max(1, (height * scale).floor())
  );
}

double _displayScale(int width, int height) =>
    min(8192 / max(width, height), sqrt(4000000 / (width * height)));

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

/// These diagnostics contain only format names and sizes, never ZIP paths.
class ComicDirectoryError extends FormatException {
  const ComicDirectoryError(super.message);
}

class _IndexedComic {
  const _IndexedComic({
    required this.headers,
    required this.metas,
    required this.unsupported,
  });

  final List<ZipFileHeader> headers;
  final List<ComicPageMeta> metas;
  final Map<String, int> unsupported;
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
  // Preserve page numbers shared with native readers. Report skipped images
  // separately instead of inserting placeholders in the numbering.
  static final _otherImages = RegExp(
      r'\.(avif|heif|heic|jxl|tiff?|jp2|jpe|jpx|apng|jxr|svg|ico|psd|tga|qoi|webp2)$',
      caseSensitive: false);
  static const int maxScanPixels = 32000000;
  static const int _maxPageBytes = 32 << 20;

  List<ComicPageMeta> listPages({
    required String filePath,
    required String cacheKey,
  }) {
    return _getIndexed(filePath: filePath, cacheKey: cacheKey).metas;
  }

  ({List<ComicPageMeta> pages, Map<String, int> unsupported}) manifest({
    required String filePath,
    required String cacheKey,
  }) {
    final comic = _getIndexed(filePath: filePath, cacheKey: cacheKey);
    return (pages: comic.metas, unsupported: comic.unsupported);
  }

  final _pages = LinkedHashMap<String, ComicPage>();
  int _bytes = 0;
  Future<void> _pending = Future.value();

  Future<ComicPage> readPage({
    required String filePath,
    required String cacheKey,
    required int index,
    String variant = 'original',
  }) =>
      withPage(
        filePath: filePath,
        cacheKey: cacheKey,
        index: index,
        variant: variant,
        use: (page) => page,
      );

  /// Keep decoding and cropping in the same serial queue. Only the original
  /// scan or display variant is cached, never a user's selection.
  Future<T> withPage<T>({
    required String filePath,
    required String cacheKey,
    required int index,
    required String variant,
    required FutureOr<T> Function(ComicPage) use,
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
    }).then<T>(use);
    _pending = job.then<void>((_) {}, onError: (Object _) {});
    return job;
  }

  static Future<ComicPage> _load(
          String path, ZipFileHeader entry, String variant) =>
      Isolate.run(() {
        try {
          final bytes = _readHeaderBytes(path, entry);
          final name = entry.filename;
          var (decoder, info) = _scan(bytes);
          final scale = variant == 'thumb'
              ? 200 / max(info.width, info.height)
              : _displayScale(info.width, info.height);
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

  static (img.Decoder, img.DecodeInfo) _scan(Uint8List bytes) {
    img.Decoder.defaultMaxPixels = maxScanPixels;
    final decoder = switch (bytes.first) {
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
        info.width > maxScanPixels ~/ info.height) {
      throw const FormatException('Invalid scan dimensions');
    }
    return (decoder, info);
  }

  /// A broken opening scan must not hide a later usable cover. Run the walk
  /// off the HTTP isolate, keeping at most one candidate inflated at a time.
  Future<({Uint8List bytes, String ext})?> extractCover({
    required String filePath,
    required String cacheKey,
  }) async {
    try {
      final entries =
          _getIndexed(filePath: filePath, cacheKey: cacheKey).headers;
      return await Isolate.run(() {
        for (final entry in entries) {
          try {
            final bytes = _readHeaderBytes(filePath, entry);
            _scan(bytes);
            final ext = _detectImageExt(bytes);
            if (ext != null) return (bytes: bytes, ext: ext);
          } catch (_) {
            // Try the next image without moving the reader's page indices.
          }
        }
        return null;
      });
    } catch (_) {
      return null;
    }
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
      final unsupported = <String, int>{};
      for (final entry
          in directory.headers(input, verify: true, files: false)) {
        if (directory.centralDirectorySize > _maxCentralDirBytes) {
          throw const ComicDirectoryError('漫画目录超过 32 MiB，无法完整读取。');
        }
        final name = entry.filename.replaceAll('\\', '/');
        final rawParts = name.split('/');
        final parts = rawParts.where((part) => part != '.').toList();
        final mode = (entry.externalFileAttributes >> 16) & 0xf000;
        if (name.contains('\x00') ||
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
        if (!_imageExt.hasMatch(name)) {
          final ext = _otherImages.firstMatch(name)?[1]?.toLowerCase();
          if (ext != null) unsupported[ext] = (unsupported[ext] ?? 0) + 1;
          continue;
        }
        entry.filename = parts.join('/');
        entry.extraField = null;
        entry.fileComment = '';
        headers.add(entry);
      }

      if (headers.isEmpty) {
        if (unsupported.isNotEmpty) {
          final formats = unsupported.keys.join('、').toUpperCase();
          throw ComicDirectoryError(
              '漫画中只有暂不支持的图片格式（$formats），请转换为 JPEG、PNG 或 WebP 后再导入。');
        }
        throw const ComicDirectoryError('没有找到可显示的漫画图片。');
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
      return _IndexedComic(
          headers: headers,
          metas: metas,
          unsupported: Map.unmodifiable(unsupported));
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

  static String? _detectImageExt(Uint8List bytes) {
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
    return null;
  }
}
