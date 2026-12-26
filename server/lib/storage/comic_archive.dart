import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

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

  ({Uint8List bytes, String mimeType, String name}) readPage({
    required String filePath,
    required String cacheKey,
    required int index,
  }) {
    final indexed = _getIndexed(filePath: filePath, cacheKey: cacheKey);
    if (index < 0 || index >= indexed.headers.length) {
      throw RangeError.index(index, indexed.headers, 'index');
    }
    final header = indexed.headers[index];
    final meta = indexed.metas[index];
    final bytes = _readHeaderBytes(filePath, header);
    return (bytes: bytes, mimeType: meta.mimeType, name: meta.name);
  }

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
      for (final entry in directory.headers(input, verify: true, files: false)) {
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
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4e && bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46) {
      return '.webp';
    }
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) return '.gif';
    if (bytes[0] == 0x42 && bytes[1] == 0x4d) return '.bmp';
    final ext = p.extension(fileName).toLowerCase();
    return ext.isEmpty ? null : ext;
  }

  /// Natural string comparator matching `package:collection`'s `compareNatural`:
  /// orders numeric segments by numeric value (`page2.jpg` before `page10.jpg`).
  static int compareNatural(String a, String b) {
    var i = 0;
    var j = 0;
    final lenA = a.length;
    final lenB = b.length;

    while (i < lenA && j < lenB) {
      final ca = a.codeUnitAt(i);
      final cb = b.codeUnitAt(j);
      final da = _isDigit(ca);
      final db = _isDigit(cb);

      if (da && db) {
        var iStart = i;
        while (iStart < lenA && a.codeUnitAt(iStart) == 0x30) {
          iStart++;
        }
        var jStart = j;
        while (jStart < lenB && b.codeUnitAt(jStart) == 0x30) {
          jStart++;
        }

        var iEnd = iStart;
        while (iEnd < lenA && _isDigit(a.codeUnitAt(iEnd))) {
          iEnd++;
        }
        var jEnd = jStart;
        while (jEnd < lenB && _isDigit(b.codeUnitAt(jEnd))) {
          jEnd++;
        }

        final sigLenA = iEnd - iStart;
        final sigLenB = jEnd - jStart;
        if (sigLenA != sigLenB) return sigLenA.compareTo(sigLenB);

        for (var k = 0; k < sigLenA; k++) {
          final diff =
              a.codeUnitAt(iStart + k).compareTo(b.codeUnitAt(jStart + k));
          if (diff != 0) return diff;
        }
        final totalLenA = iEnd - i;
        final totalLenB = jEnd - j;
        if (totalLenA != totalLenB) return totalLenA.compareTo(totalLenB);
        i = iEnd;
        j = jEnd;
      } else {
        if (ca != cb) return ca.compareTo(cb);
        i++;
        j++;
      }
    }
    return (lenA - i).compareTo(lenB - j);
  }

  static bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;
}
