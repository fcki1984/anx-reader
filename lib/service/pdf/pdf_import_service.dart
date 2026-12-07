import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/pdf/pdf_metadata_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as path;
import 'package:pdfrx/pdfrx.dart';

enum PdfImportFailureKind {
  fileNotFound,
  corruptOrUnreadable,
  emptyDocument,
}

class PdfImportException implements Exception {
  const PdfImportException(this.kind, this.message, [this.cause]);

  final PdfImportFailureKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() => 'PdfImportException($kind): $message';
}

enum PdfCoverRenderStatus {
  rendered,
  passwordRequired,
  renderFailed,
}

class PdfCoverProbeResult {
  const PdfCoverProbeResult({
    required this.status,
    this.coverBytes,
    this.error,
  });

  final PdfCoverRenderStatus status;
  final Uint8List? coverBytes;
  final Object? error;
}

class PdfImportResult {
  const PdfImportResult({
    required this.title,
    required this.author,
    this.coverBytes,
    this.isEncrypted = false,
    this.coverRenderFailed = false,
  });

  final String title;
  final String author;
  final Uint8List? coverBytes;
  final bool isEncrypted;
  final bool coverRenderFailed;
}

typedef PdfOpenAndRenderCoverFn = Future<PdfCoverProbeResult> Function(
  String filePath,
);
typedef PdfSaveCoverFileFn = Future<String?> Function(
  Uint8List coverBytes,
  String dbCoverBase,
);
typedef PdfUpdateBookCoverFn = Future<void> Function(Book book);
typedef PdfDeleteCoverFileFn = Future<void> Function(String fullPath);
typedef PdfResolveBasePathFn = String Function(String relativePath);

/// Native PDF metadata & cover extraction service powered by `pdfrx` (PDFium)
/// and bounded-memory ownership-verified metadata parsing.
///
/// Explicitly separates:
/// 1. Password-protected PDFs -> imported with placeholder cover (`isEncrypted: true`).
/// 2. Corrupt / unreadable / 0-page PDFs -> throws [PdfImportException] so the
///    import flow reports failure instead of silently inserting a broken book.
/// 3. Valid PDF whose cover render/encode fails -> logs warning and imports with
///    placeholder cover (`coverRenderFailed: true`).
class PdfImportService {
  const PdfImportService._();

  static const int _coverTargetWidth = 600;
  static const int _coverMaxHeight = 1600;
  static const int _coverJpegQuality = 88;

  static Future<PdfImportResult> extractImportData(
    File file, {
    PdfOpenAndRenderCoverFn? probeAndRenderCover,
  }) async {
    if (!await file.exists()) {
      throw PdfImportException(
        PdfImportFailureKind.fileNotFound,
        'PDF file does not exist: ${file.path}',
      );
    }

    final fallbackTitle = path.basenameWithoutExtension(file.path);
    final parsed = await PdfMetadataParser.parseFile(file.path);
    final title = (parsed.title == null || parsed.title!.trim().isEmpty)
        ? fallbackTitle
        : parsed.title!.trim();
    final author = (parsed.author == null || parsed.author!.trim().isEmpty)
        ? 'Unknown'
        : parsed.author!.trim();

    final probe = await (probeAndRenderCover ?? _openAndRenderCover)(file.path);
    switch (probe.status) {
      case PdfCoverRenderStatus.rendered:
        return PdfImportResult(
          title: title,
          author: author,
          coverBytes: probe.coverBytes,
          isEncrypted: false,
          coverRenderFailed: false,
        );
      case PdfCoverRenderStatus.passwordRequired:
        AnxLog.info(
          'PdfImportService: Password-protected PDF imported with placeholder cover: ${file.path}',
        );
        return PdfImportResult(
          title: title,
          author: author,
          coverBytes: null,
          isEncrypted: true,
          coverRenderFailed: false,
        );
      case PdfCoverRenderStatus.renderFailed:
        AnxLog.warning(
          'PdfImportService: PDF opened successfully but cover render failed for ${file.path}: ${probe.error}',
        );
        return PdfImportResult(
          title: title,
          author: author,
          coverBytes: null,
          isEncrypted: false,
          coverRenderFailed: true,
        );
    }
  }

  /// Opens the PDF with `pdfrx` to verify structural readability and renders
  /// page 1 into JPEG bytes.
  ///
  /// - Throws [PdfImportException] if the PDF is corrupt, unreadable, or has 0 pages.
  /// - Returns [PdfCoverRenderStatus.passwordRequired] on [PdfPasswordException].
  /// - Returns [PdfCoverRenderStatus.renderFailed] only if the document opened
  ///   cleanly with >= 1 page, yet rasterizing/encoding page 1 failed.
  static Future<PdfCoverProbeResult> _openAndRenderCover(
    String filePath,
  ) async {
    await pdfrxFlutterInitialize();

    final PdfDocument document;
    try {
      document = await PdfDocument.openFile(
        filePath,
        useProgressiveLoading: true,
      );
    } on PdfPasswordException {
      return const PdfCoverProbeResult(
        status: PdfCoverRenderStatus.passwordRequired,
      );
    } catch (e) {
      throw PdfImportException(
        PdfImportFailureKind.corruptOrUnreadable,
        'Failed to open PDF file "$filePath": $e',
        e,
      );
    }

    try {
      if (document.pages.isEmpty) {
        throw PdfImportException(
          PdfImportFailureKind.emptyDocument,
          'PDF file "$filePath" contains no pages.',
        );
      }

      try {
        final page = document.pages.first;
        final safePageWidth = page.width > 0 ? page.width : 595.0;
        final safePageHeight = page.height > 0 ? page.height : 842.0;

        final targetWidth = _coverTargetWidth;
        final targetHeight = (targetWidth * safePageHeight / safePageWidth)
            .round()
            .clamp(1, _coverMaxHeight);

        final rendered = await page.render(
          width: targetWidth,
          height: targetHeight,
          fullWidth: targetWidth.toDouble(),
          fullHeight: targetHeight.toDouble(),
          backgroundColor: 0xFFFFFFFF,
        );
        if (rendered == null) {
          return const PdfCoverProbeResult(
            status: PdfCoverRenderStatus.renderFailed,
            error: 'page.render returned null',
          );
        }
        try {
          final image = img.Image.fromBytes(
            width: rendered.width,
            height: rendered.height,
            bytes: rendered.pixels.buffer,
            bytesOffset: rendered.pixels.offsetInBytes,
            numChannels: 4,
            order: img.ChannelOrder.bgra,
          );
          final jpeg = Uint8List.fromList(
            img.encodeJpg(image, quality: _coverJpegQuality),
          );
          if (jpeg.isEmpty) {
            return const PdfCoverProbeResult(
              status: PdfCoverRenderStatus.renderFailed,
              error: 'Encoded JPEG is empty',
            );
          }
          return PdfCoverProbeResult(
            status: PdfCoverRenderStatus.rendered,
            coverBytes: jpeg,
          );
        } finally {
          rendered.dispose();
        }
      } catch (e) {
        return PdfCoverProbeResult(
          status: PdfCoverRenderStatus.renderFailed,
          error: e,
        );
      }
    } finally {
      await document.dispose();
    }
  }

  /// Renders page 1 of the PDF at [filePath] into JPEG bytes.
  ///
  /// Throws [PdfPasswordException] if the PDF requires a password, or
  /// [PdfImportException] if the document cannot be opened.
  static Future<Uint8List?> renderCoverBytes(String filePath) async {
    final probe = await _openAndRenderCover(filePath);
    if (probe.status == PdfCoverRenderStatus.passwordRequired) {
      throw const PdfPasswordException('Password required');
    }
    return probe.coverBytes;
  }

  /// Re-renders page 1 as cover for an existing PDF [Book], preserving all
  /// existing book metadata, reading progress, MD5, and annotations.
  ///
  /// Atomicity guarantee:
  /// 1. Render new cover bytes first (failure -> preserve old cover).
  /// 2. Write new cover file to a new path and verify disk write succeeded
  ///    (failure -> preserve old cover, do not touch DB).
  /// 3. Update book in DB (failure -> roll back in-memory `book.coverPath`,
  ///    delete newly written cover file, preserve old cover).
  /// 4. Delete old cover file ONLY AFTER both disk write and DB update succeed.
  static Future<bool> resetPdfBookCover(
    Book book, {
    Future<Uint8List?> Function(String filePath)? renderCover,
    PdfSaveCoverFileFn? saveCoverFile,
    PdfUpdateBookCoverFn? updateBook,
    PdfDeleteCoverFileFn? deleteFile,
    PdfResolveBasePathFn? resolveBasePath,
    String? sourceFilePathOverride,
  }) async {
    final sourcePath = sourceFilePathOverride ?? book.fileFullPath;
    final file = File(sourcePath);
    if (!await file.exists()) return false;

    final pathResolver = resolveBasePath ?? getBasePath;
    final saver = saveCoverFile ??
        (bytes, base) => trySaveCoverBytesToLocal(bytes, base);
    final updater = updateBook ?? (b) => bookDao.updateBook(b);
    final deleter = deleteFile ??
        (fullPath) async {
          final f = File(fullPath);
          if (await f.exists()) {
            await f.delete();
          }
        };

    try {
      final coverBytes =
          await (renderCover ?? renderCoverBytes)(file.path);
      if (coverBytes == null || coverBytes.isEmpty) {
        return false;
      }

      final oldDbCoverPath = book.coverPath;
      final oldUpdateTime = book.updateTime;
      final oldCoverFullPath =
          oldDbCoverPath.isNotEmpty ? pathResolver(oldDbCoverPath) : null;

      final stem = path.basenameWithoutExtension(book.filePath);
      final dbCoverBase =
          'cover/$stem-${DateTime.now().millisecondsSinceEpoch}';
      final newDbCoverPath = await saver(coverBytes, dbCoverBase);
      if (newDbCoverPath == null || newDbCoverPath.isEmpty) {
        AnxLog.warning(
          'PdfImportService: Cover disk write failed; keeping existing cover: $oldDbCoverPath',
        );
        return false;
      }

      final newCoverFullPath = pathResolver(newDbCoverPath);
      try {
        book.coverPath = newDbCoverPath;
        book.updateTime = DateTime.now();
        await updater(book);
      } catch (e, s) {
        // Roll back in-memory fields & clean up newly written orphan cover.
        book.coverPath = oldDbCoverPath;
        book.updateTime = oldUpdateTime;
        try {
          if (newCoverFullPath != oldCoverFullPath) {
            await deleter(newCoverFullPath);
          }
        } catch (_) {}
        AnxLog.warning(
          'PdfImportService: DB update failed during cover reset; preserved old cover: $e',
          s,
        );
        return false;
      }

      // Only delete old cover after BOTH new file write AND DB update succeeded.
      if (oldCoverFullPath != null &&
          oldCoverFullPath != newCoverFullPath &&
          !oldDbCoverPath.endsWith('default_cover.png')) {
        try {
          await deleter(oldCoverFullPath);
        } catch (_) {}
      }
      return true;
    } on PdfPasswordException {
      AnxLog.info(
        'PdfImportService: Cannot reset cover of password-protected PDF: $sourcePath',
      );
      return false;
    } on PdfImportException catch (e) {
      AnxLog.warning(
        'PdfImportService: Cannot reset cover of unreadable PDF: $e',
      );
      return false;
    } catch (e, s) {
      AnxLog.warning('PdfImportService: resetPdfBookCover failed: $e', s);
      return false;
    }
  }
}
