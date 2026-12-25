import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

/// A source check inside an EPUB must not take over the active reading session.
class PdfReferencePreview extends StatefulWidget {
  const PdfReferencePreview(
      {super.key, required this.book, required this.passage});

  final Book book;
  final NoteReference passage;

  @override
  State<PdfReferencePreview> createState() => _PdfReferencePreviewState();
}

class _PdfReferencePreviewState extends State<PdfReferencePreview> {
  final _annotations = PdfAnnotationManager();

  @override
  void dispose() {
    _annotations.dispose();
    super.dispose();
  }

  Future<void> _locate(PdfDocument document, PdfViewerController viewer) async {
    if (!mounted) return;
    final passage = widget.passage;
    final cfi = passage.cfi;
    if (PdfLocator.decodeSelectionAnchor(cfi) == null &&
        PdfLocator.decodeRegionAnchor(cfi) == null) {
      return;
    }
    _annotations.attachDocument(document);
    final target = await _annotations.resolveLocationForJump(
      cfi,
      expectedContent: passage.content,
    );
    if (!mounted || !viewer.isReady) return;
    if (!target.isResolved) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).pdfAnnotationNotFound)));
      return;
    }
    await viewer.goToRectInsidePage(
      pageNumber: target.pageNumber!,
      rect: target.rects.first,
      anchor: PdfPageAnchor.center,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200),
    );
    if (!mounted) return;
    _annotations.addListener(viewer.invalidate);
    _annotations.showPassage(target);
  }

  @override
  Widget build(BuildContext context) {
    final passage = widget.passage;
    return Scaffold(
      appBar: AppBar(title: Text(passage.label)),
      body: PdfViewer.file(
        widget.book.fileFullPath,
        initialPageNumber: PdfLocator.extractPageNumber(passage.cfi)!,
        passwordProvider: () async {
          if (!context.mounted || ModalRoute.isCurrentOf(context) != true) {
            return null;
          }
          final password = await requestPdfPassword(context);
          if (password == null &&
              context.mounted &&
              ModalRoute.isCurrentOf(context) == true) {
            Navigator.pop(context);
          }
          return password;
        },
        params: PdfViewerParams(
          onViewerReady: _locate,
          pagePaintCallbacks: [_annotations.paintPage],
          errorBannerBuilder: (ctx, _, __, ___) =>
              Center(child: Text(L10n.of(ctx).noteReferenceUnavailable)),
        ),
      ),
    );
  }
}
