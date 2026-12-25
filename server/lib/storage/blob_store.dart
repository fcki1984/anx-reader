import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

class StoredBlob {
  const StoredBlob({
    required this.sha256,
    required this.md5,
    required this.kind,
    required this.ext,
    required this.sizeBytes,
    required this.mimeType,
    required this.relPath,
  });

  final String sha256;
  final String md5;
  final String kind;
  final String ext;
  final int sizeBytes;
  final String mimeType;
  final String relPath;
}

/// Content-addressed blob storage under `<dataDir>/blobs/`.
/// Writes atomically via temp file + rename so partial uploads never leak.
class BlobStore {
  BlobStore(this.dataDir)
      : blobsRoot = p.join(dataDir, 'blobs'),
        tmpRoot = p.join(dataDir, 'tmp') {
    Directory(blobsRoot).createSync(recursive: true);
    Directory(tmpRoot).createSync(recursive: true);
  }

  final String dataDir;
  final String blobsRoot;
  final String tmpRoot;
  static const _uuid = Uuid();

  void cleanupOrphanTempFiles() {
    final dir = Directory(tmpRoot);
    if (!dir.existsSync()) return;
    for (final entity in dir.listSync()) {
      if (entity is File && p.basename(entity.path).startsWith('.blob-')) {
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
  }

  String absolutePath(String relPath) {
    final clean = p.normalize(relPath);
    if (clean.startsWith('..') || p.isAbsolute(clean)) {
      throw ArgumentError('Unsafe blob path: $relPath');
    }
    return p.join(blobsRoot, clean);
  }

  Future<StoredBlob> putBytes(
    Uint8List bytes, {
    required String kind,
    required String originalFileName,
  }) async {
    return putStream(
      Stream<List<int>>.value(bytes),
      kind: kind,
      originalFileName: originalFileName,
    );
  }

  Future<StoredBlob> putStream(
    Stream<List<int>> stream, {
    required String kind,
    required String originalFileName,
    String? expectedSha256,
  }) async {
    final ext = _sanitizeExt(originalFileName, kind);
    final tmpPath = p.join(tmpRoot, '.blob-${_uuid.v4()}.part');
    final tmpFile = File(tmpPath);
    final sink = tmpFile.openWrite();

    final shaDigestSink = _DigestSink();
    final md5DigestSink = _DigestSink();
    final shaInput = sha256.startChunkedConversion(shaDigestSink);
    final md5Input = md5.startChunkedConversion(md5DigestSink);
    var size = 0;

    try {
      await for (final chunk in stream) {
        if (chunk.isEmpty) continue;
        size += chunk.length;
        shaInput.add(chunk);
        md5Input.add(chunk);
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      shaInput.close();
      md5Input.close();

      final shaHex = shaDigestSink.value.toString();
      final md5Hex = md5DigestSink.value.toString();
      if (expectedSha256 != null &&
          expectedSha256.isNotEmpty &&
          expectedSha256.toLowerCase() != shaHex) {
        throw FormatException(
          'SHA-256 mismatch: expected $expectedSha256, got $shaHex',
        );
      }

      final relPath = _buildRelPath(kind, shaHex, ext);
      final target = File(absolutePath(relPath));
      await target.parent.create(recursive: true);

      if (await target.exists()) {
        await tmpFile.delete();
      } else {
        await tmpFile.rename(target.path);
      }

      return StoredBlob(
        sha256: shaHex,
        md5: md5Hex,
        kind: kind,
        ext: ext,
        sizeBytes: size,
        mimeType: _resolveMime(ext, kind),
        relPath: relPath,
      );
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Zero-upload local ingest from VPS directory (`copy` or `hardlink`).
  /// Always computes SHA-256 and MD5 without mutating [sourceFile].
  Future<StoredBlob> ingestLocalFile(
    File sourceFile, {
    required String kind,
    bool hardlink = false,
  }) async {
    final ext = _sanitizeExt(sourceFile.path, kind);
    final shaDigestSink = _DigestSink();
    final md5DigestSink = _DigestSink();
    final shaInput = sha256.startChunkedConversion(shaDigestSink);
    final md5Input = md5.startChunkedConversion(md5DigestSink);
    var size = 0;

    await for (final chunk in sourceFile.openRead()) {
      size += chunk.length;
      shaInput.add(chunk);
      md5Input.add(chunk);
    }
    shaInput.close();
    md5Input.close();

    final shaHex = shaDigestSink.value.toString();
    final md5Hex = md5DigestSink.value.toString();
    final relPath = _buildRelPath(kind, shaHex, ext);
    final target = File(absolutePath(relPath));
    await target.parent.create(recursive: true);

    if (!await target.exists()) {
      var linked = false;
      if (hardlink && (Platform.isLinux || Platform.isMacOS)) {
        final res = await Process.run('ln', [sourceFile.path, target.path]);
        linked = res.exitCode == 0 && await target.exists();
      }
      if (!linked) {
        final tmpPath = p.join(tmpRoot, '.blob-${_uuid.v4()}.copy');
        try {
          await sourceFile.copy(tmpPath);
          if (await target.exists()) {
            await File(tmpPath).delete();
          } else {
            await File(tmpPath).rename(target.path);
          }
        } catch (_) {
          if (await File(tmpPath).exists()) {
            await File(tmpPath).delete();
          }
          rethrow;
        }
      }
    }

    return StoredBlob(
      sha256: shaHex,
      md5: md5Hex,
      kind: kind,
      ext: ext,
      sizeBytes: size,
      mimeType: _resolveMime(ext, kind),
      relPath: relPath,
    );
  }

  static String _buildRelPath(String kind, String shaHex, String ext) {
    final bucket = shaHex.substring(0, 2);
    return p.posix.join(kind, bucket, '$shaHex$ext');
  }

  static String _sanitizeExt(String fileName, String kind) {
    final lower = p.basename(fileName).toLowerCase();
    if (lower.endsWith('.fb2.zip')) return '.fb2.zip';
    final rawExt = p.extension(lower);
    if (RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(rawExt)) {
      return rawExt;
    }
    return switch (kind) {
      'cover' => '.png',
      'font' => '.ttf',
      'bgimg' => '.jpg',
      _ => '.bin',
    };
  }

  static String _resolveMime(String ext, String kind) {
    return switch (ext) {
      '.epub' => 'application/epub+zip',
      '.pdf' => 'application/pdf',
      '.cbz' => 'application/vnd.comicbook+zip',
      '.mobi' || '.azw3' => 'application/x-mobipocket-ebook',
      '.fb2' => 'application/x-fictionbook+xml',
      '.txt' => 'text/plain; charset=utf-8',
      '.ttf' => 'font/ttf',
      '.otf' => 'font/otf',
      '.woff2' => 'font/woff2',
      _ => lookupMimeType('file$ext') ??
          (kind == 'cover' ? 'image/png' : 'application/octet-stream'),
    };
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
