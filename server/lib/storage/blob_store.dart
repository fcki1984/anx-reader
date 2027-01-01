import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_sync_core/cover_format.dart';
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

  // The uploads themselves can run in parallel. Serialize the final
  // check-and-rename for a single destination: Windows can refuse a second
  // rename while the first copy is being opened by a reader or another retry.
  final _promotions = <String, Future<void>>{};

  Future<bool> _installIfNeeded(String relPath, String digest,
      Future<void> Function(File) install) async {
    final previous = _promotions[relPath];
    final done = Completer<void>();
    _promotions[relPath] = done.future;
    try {
      if (previous != null) await previous;
      final target = File(absolutePath(relPath));
      await target.parent.create(recursive: true);
      if (await target.exists() &&
          (await sha256.bind(target.openRead()).first).toString() == digest) {
        return false;
      }
      await install(target);
      return true;
    } finally {
      if (identical(_promotions[relPath], done.future)) {
        _promotions.remove(relPath);
      }
      done.complete();
    }
  }

  // A converted TXT has two independent files. Reinstall only the registered
  // source if lost or damaged, without regenerating the EPUB or its anchors.
  Future<bool> restoreTextSource(File staged, String relPath, String digest) {
    if (relPath != _buildRelPath('source', digest, '.txt')) {
      throw const FileSystemException('Unexpected text source location');
    }
    return _installIfNeeded(relPath, digest, (target) async {
      if ((await sha256.bind(staged.openRead()).first).toString() != digest) {
        throw const FormatException('Different edition');
      }
      await staged.rename(target.path);
    });
  }

  void cleanupOrphanTempFiles() {
    final dir = Directory(tmpRoot);
    if (!dir.existsSync()) return;
    // Directory.createTemp uses six alphanumeric characters on POSIX and
    // eight hex digits on Windows. Leave other similarly named files alone.
    final conversion =
        RegExp(r'^anx-convert-(?:[A-Za-z0-9]{6}|[0-9a-fA-F]{8})$');
    for (final entity in dir.listSync(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is File &&
              (name.startsWith('.blob-') ||
                  name.endsWith('.epub') &&
                      conversion.hasMatch(p.basenameWithoutExtension(name))) ||
          entity is Directory && conversion.hasMatch(name)) {
        try {
          entity.deleteSync(recursive: entity is Directory);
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

  // Detect existing extensionless artwork as well as future uploads. A
  // damaged or non-image payload must never receive an active web MIME type.
  static Future<String> coverType(File file) async {
    if (!await file.exists()) return 'application/octet-stream';
    final input = await file.open();
    try {
      final bytes = await input.read(8192);
      final mime = lookupMimeType('', headerBytes: bytes);
      if (mime != null && mime.startsWith('image/')) return mime;
      if (hasSvgRoot(bytes)) return 'image/svg+xml';
      return 'application/octet-stream';
    } finally {
      await input.close();
    }
  }

  Future<StoredBlob> putBytes(
    Uint8List bytes, {
    required String kind,
    required String originalFileName,
    FutureOr<void> Function(File file, String md5)? beforePromote,
  }) async {
    Stream<List<int>> blocks() async* {
      const step = 256 << 10;
      for (var start = 0; start < bytes.length; start += step) {
        yield Uint8List.sublistView(
            bytes, start, (start + step).clamp(0, bytes.length));
      }
    }

    return putStream(
      blocks(),
      kind: kind,
      originalFileName: originalFileName,
      beforePromote: beforePromote,
    );
  }

  Future<StoredBlob> putStream(
    Stream<List<int>> stream, {
    required String kind,
    required String originalFileName,
    String? expectedSha256,
    String? expectedMd5,
    FutureOr<void> Function(File file, String md5)? beforePromote,
  }) async {
    final ext = _sanitizeExt(originalFileName, kind);
    // A native TXT may be an EPUB with its original digest embedded.
    final suffix = beforePromote != null && ext == '.epub' ? '.epub' : '';
    final tmpPath = p.join(tmpRoot, '.blob-${_uuid.v4()}.part$suffix');
    final tmpFile = File(tmpPath);

    final shaDigestSink = _DigestSink();
    final md5DigestSink = _DigestSink();
    final shaInput = sha256.startChunkedConversion(shaDigestSink);
    final md5Input = md5.startChunkedConversion(md5DigestSink);
    var size = 0;

    try {
      // Explicitly await the open, each write and the close. A failed
      // output must never reach the digest check or the final rename.
      final file = await tmpFile.open(mode: FileMode.write);
      try {
        await for (final chunk in stream) {
          size += chunk.length;
          shaInput.add(chunk);
          md5Input.add(chunk);
          await file.writeFrom(chunk);
        }
        if (await file.length() != size) {
          throw const FileSystemException('Incomplete temporary upload');
        }
      } finally {
        await file.close();
      }
      shaInput.close();
      md5Input.close();

      final shaHex = shaDigestSink.value.toString();
      final md5Hex = md5DigestSink.value.toString();
      if (expectedMd5 != null && md5Hex != expectedMd5) {
        throw const FormatException('Different edition');
      }
      if (expectedSha256 != null &&
          expectedSha256.isNotEmpty &&
          expectedSha256.toLowerCase() != shaHex) {
        throw FormatException(
          'SHA-256 mismatch: expected $expectedSha256, got $shaHex',
        );
      }

      if (beforePromote != null) await beforePromote(tmpFile, md5Hex);
      final relPath = _buildRelPath(kind, shaHex, ext);
      final installed = await _installIfNeeded(relPath, shaHex, (target) async {
        await tmpFile.rename(target.path);
      });
      if (!installed) await tmpFile.delete();

      return StoredBlob(
        sha256: shaHex,
        md5: md5Hex,
        kind: kind,
        ext: ext,
        sizeBytes: size,
        mimeType: kind == 'cover'
            ? await coverType(File(absolutePath(relPath)))
            : _resolveMime(ext, kind),
        relPath: relPath,
      );
    } catch (_) {
      try {
        await tmpFile.delete();
      } on FileSystemException {
        // A missing file needs no cleanup. Retry abandoned parts at startup.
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
    bool inspectOnly = false,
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
    final info = StoredBlob(
      sha256: shaHex,
      md5: md5Hex,
      kind: kind,
      ext: ext,
      sizeBytes: size,
      mimeType: kind == 'cover'
          ? await coverType(sourceFile)
          : _resolveMime(ext, kind),
      relPath: relPath,
    );
    if (inspectOnly) return info;
    await _installIfNeeded(relPath, shaHex, (target) async {
      // A retry can find a damaged or incomplete file from an earlier copy.
      // Replace the directory entry atomically, never write through a hard link.
      final tmp = File(p.join(tmpRoot, '.blob-${_uuid.v4()}.copy'));
      try {
        var linked = false;
        if (hardlink && (Platform.isLinux || Platform.isMacOS)) {
          final res =
              await Process.run('ln', [sourceFile.absolute.path, tmp.path]);
          linked = res.exitCode == 0 && await tmp.exists();
        }
        if (!linked) await sourceFile.copy(tmp.path);
        if ((await sha256.bind(tmp.openRead()).first).toString() != shaHex) {
          throw const FormatException('File changed during copy');
        }
        await tmp.rename(target.path);
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
    });
    return info;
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
      '.txt' || '.md' || '.markdown' => 'text/plain; charset=utf-8',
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
