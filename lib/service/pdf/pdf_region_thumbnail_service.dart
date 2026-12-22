import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

/// Lazily renders and disk-caches cropped JPEG thumbnails for scanned-PDF
/// region highlight notes (`pdf-rect:v1:...`) without modifying the SQLite
/// schema or bloating WebDAV sync payloads.
class PdfRegionThumbnailService {
  PdfRegionThumbnailService._();

  static const String cacheSubdirName = 'pdf_region_thumbs';
  static const int _maxThumbWidth = 640;
  static const int _maxThumbHeight = 480;
  static const int _jpegQuality = 86;

  static final Map<String, Future<File?>> _inFlight = {};
  static final Map<String, Future<void>> _fileLocks = {};

  /// Deterministic cache file name for a given [bookId] and [region].
  static String cacheFileNameFor(int bookId, PdfRegionAnchor region) {
    int q(double v) => (v.clamp(0.0, 1.0) * 10000).round();
    return 'b${bookId}_p${region.pageNumber}_${q(region.left)}_${q(region.top)}_${q(region.right)}_${q(region.bottom)}.jpg';
  }

  static Uint8List? _encodeThumbnail(Uint8List imageBytes) {
    final decoded = img.decodeImage(imageBytes);
    if (decoded == null) return null;
    img.Image resized = decoded;
    if (decoded.width > _maxThumbWidth || decoded.height > _maxThumbHeight) {
      final scale = math.min(
        _maxThumbWidth / decoded.width,
        _maxThumbHeight / decoded.height,
      );
      resized = img.copyResize(
        decoded,
        width: math.max(2, (decoded.width * scale).round()),
        height: math.max(2, (decoded.height * scale).round()),
      );
    }
    final jpg =
        Uint8List.fromList(img.encodeJpg(resized, quality: _jpegQuality));
    return jpg.isEmpty ? null : jpg;
  }

  /// Pre-warms the thumbnail cache directly from already captured PNG bytes
  /// (e.g. right after saving a note in `PdfRegionCaptureOverlay`), avoiding
  /// any redundant PDFium re-render.
  static Future<File?> cacheThumbnailFromImageBytes({
    required int bookId,
    required PdfRegionAnchor region,
    required Uint8List imageBytes,
  }) async {
    if (imageBytes.isEmpty) return null;
    try {
      final target = await _resolveCacheFile(bookId, region, createDir: true);
      final jpg = await Isolate.run(() => _encodeThumbnail(imageBytes));
      if (jpg == null) return null;
      await _writeAtomically(target, jpg);
      return target;
    } catch (e) {
      AnxLog.warning('PdfRegionThumbnailService: pre-warm failed: $e');
      return null;
    }
  }

  /// Returns an existing cached thumbnail file if already present on disk.
  static Future<File?> getCachedThumbnail({
    required int bookId,
    required PdfRegionAnchor region,
  }) async {
    final target = await _resolveCacheFile(bookId, region, createDir: false);
    if (await target.exists()) {
      try {
        final bytes = await target.readAsBytes();
        if (bytes.length > 2 &&
            bytes[0] == 0xFF &&
            bytes[1] == 0xD8 &&
            img.decodeJpg(bytes) != null) {
          return target;
        }
      } catch (_) {
        // A partial or unreadable cache entry is disposable and must be
        // rendered again from the PDF instead of shown as a blank note.
      }
      try {
        await target.delete();
      } catch (_) {}
    }
    return null;
  }

  /// Returns the cached thumbnail for [book] + [region], or renders it lazily
  /// via PDFium (`openDocument` if available, else opening [book.fileFullPath]
  /// serialized per PDF file path).
  static Future<File?> getOrRenderThumbnail({
    required Book book,
    required PdfRegionAnchor region,
    PdfDocument? openDocument,
  }) async {
    final cached = await getCachedThumbnail(bookId: book.id, region: region);
    if (cached != null) return cached;

    final key = cacheFileNameFor(book.id, region);
    final existing = _inFlight[key];
    if (existing != null) return existing;

    final future = _renderSerialized(
      book: book,
      region: region,
      openDocument: openDocument,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      _inFlight.remove(key);
    }
  }

  static Future<File?> _renderSerialized({
    required Book book,
    required PdfRegionAnchor region,
    PdfDocument? openDocument,
  }) async {
    final pdfPath = book.fileFullPath;
    final prev = _fileLocks[pdfPath] ?? Future<void>.value();
    final completer = Completer<void>();
    _fileLocks[pdfPath] = completer.future;

    try {
      await prev;
      // Re-check cache after waiting on lock.
      final cached = await getCachedThumbnail(bookId: book.id, region: region);
      if (cached != null) return cached;

      if (openDocument != null) {
        return await _renderFromDocument(
          document: openDocument,
          bookId: book.id,
          region: region,
        );
      }

      final file = File(pdfPath);
      if (!await file.exists()) return null;

      await pdfrxFlutterInitialize();
      final doc = await PdfDocument.openFile(
        pdfPath,
        useProgressiveLoading: true,
      );
      try {
        return await _renderFromDocument(
          document: doc,
          bookId: book.id,
          region: region,
        );
      } finally {
        await doc.dispose();
      }
    } catch (e) {
      AnxLog.warning('PdfRegionThumbnailService: render failed: $e');
      return null;
    } finally {
      completer.complete();
      if (identical(_fileLocks[pdfPath], completer.future)) {
        _fileLocks.remove(pdfPath);
      }
    }
  }

  static Future<File?> _renderFromDocument({
    required PdfDocument document,
    required int bookId,
    required PdfRegionAnchor region,
  }) async {
    if (region.pageNumber < 1 || region.pageNumber > document.pages.length) {
      return null;
    }
    final page = document.pages[region.pageNumber - 1];
    final safeW = page.width > 0 ? page.width : 595.0;
    final safeH = page.height > 0 ? page.height : 842.0;

    final regionW = math.max(0.02, region.right - region.left);
    final regionH = math.max(0.02, region.bottom - region.top);
    final scale = math.min(
      2.5,
      math.min(
        _maxThumbWidth / (safeW * regionW),
        _maxThumbHeight / (safeH * regionH),
      ),
    );
    final fullW = safeW * scale;
    final fullH = safeH * scale;
    final maxX = math.max(0, fullW.round() - 1);
    final maxY = math.max(0, fullH.round() - 1);
    final cropX = (region.left * fullW).round().clamp(0, maxX).toInt();
    final cropY = (region.top * fullH).round().clamp(0, maxY).toInt();
    final cropW = (regionW * fullW)
        .round()
        .clamp(4, math.max(4, fullW.round() - cropX))
        .toInt();
    final cropH = (regionH * fullH)
        .round()
        .clamp(4, math.max(4, fullH.round() - cropY))
        .toInt();

    final rendered = await page.render(
      x: cropX,
      y: cropY,
      width: cropW,
      height: cropH,
      fullWidth: fullW,
      fullHeight: fullH,
      backgroundColor: 0xFFFFFFFF,
    );
    if (rendered == null) return null;
    try {
      final image = img.Image.fromBytes(
        width: rendered.width,
        height: rendered.height,
        bytes: rendered.pixels.buffer,
        bytesOffset: rendered.pixels.offsetInBytes,
        numChannels: 4,
        order: img.ChannelOrder.bgra,
      );
      final jpg =
          Uint8List.fromList(img.encodeJpg(image, quality: _jpegQuality));
      if (jpg.isEmpty) return null;
      final target = await _resolveCacheFile(bookId, region, createDir: true);
      await _writeAtomically(target, jpg);
      return target;
    } finally {
      rendered.dispose();
    }
  }

  static Future<File> _resolveCacheFile(
    int bookId,
    PdfRegionAnchor region, {
    required bool createDir,
  }) async {
    final cacheDir = await getAnxCacheDir();
    final dir = Directory(p.join(cacheDir.path, cacheSubdirName));
    if (createDir && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return File(p.join(dir.path, cacheFileNameFor(bookId, region)));
  }

  static Future<void> _writeAtomically(File target, Uint8List bytes) async {
    final tmp =
        File('${target.path}.tmp.${DateTime.now().microsecondsSinceEpoch}');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await tmp.rename(target.path);
  }
}
