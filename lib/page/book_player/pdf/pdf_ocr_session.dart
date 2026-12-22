import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:anx_reader/service/pdf_ocr/line_geometry.dart';
import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:flutter/foundation.dart';
import 'package:pdfrx/pdfrx.dart';

// A single page deliberately refreshes existing recognition. Retrying the
// last page of a multi-page batch must preserve the original skip policy.
bool skipOcrPage(OcrPage? cached, {required bool replace}) =>
    cached != null && (cached.corrected || (!replace && !cached.partial));

/// Lives as long as the reader, independently of the settings sheet.
class PdfOcrSession {
  PdfOcrSession._(this.document, this.store)
      : batch = OcrBatch(document.pages.length, store.saveJob);

  static Future<PdfOcrSession> open(String hash, PdfDocument document,
      {String? title}) async {
    final store = OcrStore(hash, bookTitle: title);
    final job = await store.readJob();
    final session = PdfOcrSession._(document, store);
    session.batch.restore(job);
    return session;
  }

  final PdfDocument document;
  final OcrStore store;
  final OcrBatch batch;
  final RapidOcr local = RapidOcr();
  MineruOcr? _remote;
  VisionOcr? _vision;
  final download = ValueNotifier<double?>(null);
  bool installFailed = false;
  bool storageFailed = false;

  Future<OcrConfig> readConfig() => OcrStore.readConfig();

  /// Render exactly one page, without the reader's overlays, PDF annotations,
  /// form data, or display filters. No engine receives the source PDF.
  Future<Uint8List> render(int page, {ui.Rect? area}) async {
    final source = await document.pages[page - 1].ensureLoaded();
    if (batch.closed) throw StateError('Reader closed');
    final scale = 1920 / math.max(source.width, source.height);
    final w = source.width * scale;
    final h = source.height * scale;
    final x = area == null ? 0 : (area.left * w).ceil();
    final y = area == null ? 0 : (area.top * h).ceil();
    final image = await source.renderForDisplay(
      x: x,
      y: y,
      width: area == null ? null : math.max(1, (area.right * w).floor() - x),
      height: area == null ? null : math.max(1, (area.bottom * h).floor() - y),
      fullWidth: source.width * scale,
      fullHeight: source.height * scale,
      backgroundColor: 0xffffffff,
      annotationRenderingMode: PdfAnnotationRenderingMode.none,
    );
    if (image == null) throw StateError('Cannot render PDF page');
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      return Uint8List.sublistView(bytes!);
    } finally {
      image.dispose();
    }
  }

  Future<void> start(List<int> pages,
      {required bool remote,
      required String url,
      required String token,
      AiProvider? vision,
      ui.Rect? area}) async {
    if (batch.running || batch.closed) return;
    storageFailed = installFailed = false;
    try {
      await batch.run(
        pages: pages,
        useRemote: remote,
        useVision: vision != null,
        region: area,
        prepare: () async {
          if (vision != null) {
            _vision = VisionOcr(vision);
          } else if (remote) {
            if (!batch.closed) _remote = MineruOcr(url: url, token: token);
          } else if (!await local.isInstalled() && !batch.closed) {
            download.value = 0;
            try {
              await local.install(onProgress: (progress) {
                if (!batch.closed) download.value = progress;
              });
            } catch (_) {
              installFailed = true;
              rethrow;
            } finally {
              if (!batch.closed) download.value = null;
            }
          }
        },
        process: (page, replace) async {
          final cached = await store.read(page);
          if (batch.closed || skipOcrPage(cached, replace: replace)) {
            return;
          }
          final png = await render(page, area: area);
          if (batch.closed) return;
          final recognized = vision != null
              ? await _vision!.recognize(png)
              : remote
                  ? await _remote!.recognize(png)
                  : await local.recognize(png);
          if (batch.closed) return;
          final lines = remote || vision != null
              ? await compute(locateOcrCharacters, (png, recognized))
              : recognized;
          if (batch.closed) return;
          if (area != null) {
            await store.saveArea(page, area, lines);
          } else {
            await store.save(page, lines);
          }
        },
      );
    } catch (_) {
      storageFailed = !installFailed;
    } finally {
      _vision?.dispose();
      _vision = null;
      _remote?.dispose();
      _remote = null;
      if (batch.closed) await local.dispose();
    }
  }

  void dispose() {
    batch.dispose();
    download.dispose();
    _vision?.dispose();
    _vision = null;
    _remote?.dispose();
    _remote = null;
    if (!batch.running) unawaited(local.dispose());
  }
}
