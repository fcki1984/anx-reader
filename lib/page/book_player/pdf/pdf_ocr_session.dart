import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:flutter/foundation.dart';
import 'package:pdfrx/pdfrx.dart';

/// Lives as long as the reader, independently of the settings sheet.
class PdfOcrSession {
  PdfOcrSession._(this.document, this.store)
      : batch = OcrBatch(document.pages.length, store.saveJob);

  static Future<PdfOcrSession> open(String hash, PdfDocument document) async {
    final store = OcrStore(hash);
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
  final download = ValueNotifier<double?>(null);
  bool installFailed = false;
  bool storageFailed = false;

  Future<({String url, String token})> readConfig() => OcrStore.readConfig();

  /// Render exactly one page, without the reader's overlays, PDF annotations,
  /// form data, or display filters. Neither engine receives the source PDF.
  Future<Uint8List> render(int page) async {
    final source = await document.pages[page - 1].ensureLoaded();
    if (batch.closed) throw StateError('Reader closed');
    final scale = 1920 / math.max(source.width, source.height);
    final image = await source.renderForDisplay(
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
      required String token}) async {
    if (batch.running || batch.closed) return;
    storageFailed = installFailed = false;
    try {
      await batch.run(
        pages: pages,
        useRemote: remote,
        prepare: () async {
          if (remote) {
            await OcrStore.saveConfig(url: url, token: token);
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
          if (batch.closed ||
              (cached != null && (!replace || cached.corrected))) {
            return;
          }
          final png = await render(page);
          if (batch.closed) return;
          final lines = remote
              ? await _remote!.recognize(png)
              : await local.recognize(png);
          if (!batch.closed) await store.save(page, lines);
        },
      );
    } catch (_) {
      storageFailed = !installFailed;
    } finally {
      _remote?.dispose();
      _remote = null;
      if (batch.closed) await local.dispose();
    }
  }

  void dispose() {
    batch.dispose();
    download.dispose();
    _remote?.dispose();
    _remote = null;
    if (!batch.running) unawaited(local.dispose());
  }
}
