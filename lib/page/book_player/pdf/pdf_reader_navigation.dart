import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:flutter/material.dart';
import 'pdf_page_source.dart';
import 'package:flutter/services.dart';
import 'package:pdfrx/pdfrx.dart';

/// Bounded back/forward page jump history stack for TOC, link, and search jumps.
class PdfNavigationHistory {
  PdfNavigationHistory({this.maxEntries = 50});

  final int maxEntries;
  final List<int> _back = [];
  final List<int> _forward = [];

  bool get canGoBack => _back.isNotEmpty;
  bool get canGoForward => _forward.isNotEmpty;
  bool get hasHistory => canGoBack || canGoForward;
  int get backCount => _back.length;
  int get forwardCount => _forward.length;

  /// Records [fromPage] before jumping to another page and clears forward stack.
  void push(int fromPage) {
    if (fromPage < 1) return;
    if (_back.isNotEmpty && _back.last == fromPage) {
      _forward.clear();
      return;
    }
    _back.add(fromPage);
    if (_back.length > maxEntries) {
      _back.removeAt(0);
    }
    _forward.clear();
  }

  /// Pops the previous page from the back stack and pushes [currentPage] onto
  /// the forward stack. Returns `null` if back stack is empty.
  int? popBack(int currentPage) {
    if (_back.isEmpty) return null;
    final target = _back.removeLast();
    if (currentPage >= 1) {
      _forward.add(currentPage);
      if (_forward.length > maxEntries) {
        _forward.removeAt(0);
      }
    }
    return target;
  }

  /// Pops the next page from the forward stack and pushes [currentPage] onto
  /// the back stack. Returns `null` if forward stack is empty.
  int? popForward(int currentPage) {
    if (_forward.isEmpty) return null;
    final target = _forward.removeLast();
    if (currentPage >= 1) {
      _back.add(currentPage);
      if (_back.length > maxEntries) {
        _back.removeAt(0);
      }
    }
    return target;
  }

  void clear() {
    _back.clear();
    _forward.clear();
  }
}

/// Pure helpers for PDF zoom presets and double-tap smart zoom toggles.
class PdfZoomHelper {
  const PdfZoomHelper._();

  static const double minZoom = 0.5;
  static const double maxZoom = 6.0;

  /// Computes the target zoom for a double-tap gesture.
  ///
  /// When the user is already zoomed meaningfully past [baselineZoom], returns
  /// [baselineZoom] to restore fit-width / crop framing cleanly. Otherwise
  /// zooms in by [zoomInMultiplier] (default `2.0x`, ideal for zooming into a
  /// single column of a two-column academic paper on mobile screens).
  static double resolveDoubleTapZoom({
    required double currentZoom,
    required double baselineZoom,
    double zoomInMultiplier = 2.0,
    double tolerance = 0.15,
  }) {
    final safeBaseline = baselineZoom.clamp(minZoom, maxZoom);
    if (currentZoom > safeBaseline + tolerance) {
      return safeBaseline;
    }
    return (safeBaseline * zoomInMultiplier).clamp(minZoom, maxZoom);
  }

  static double clampZoom(double value) => value.clamp(minZoom, maxZoom);

  static String formatZoomPercent(double zoom) => '${(zoom * 100).round()}%';
}

/// Shows a reusable jump-to-page dialog (invoked from progress panel & Ctrl+G).
Future<int?> showPdfJumpToPageDialog(
  BuildContext context, {
  required int currentPage,
  required int totalPages,
}) async {
  if (totalPages <= 0) return null;
  final controller = TextEditingController(text: '$currentPage');
  final result = await showDialog<int>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('${L10n.of(ctx).readingPageCurrentPage} (1-$totalPages)'),
      content: TextField(
        controller: controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        onSubmitted: (val) {
          Navigator.pop(ctx, int.tryParse(val.trim()));
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(L10n.of(ctx).commonCancel),
        ),
        TextButton(
          onPressed: () {
            Navigator.pop(ctx, int.tryParse(controller.text.trim()));
          },
          child: Text(L10n.of(ctx).commonOk),
        ),
      ],
    ),
  );
  controller.dispose();
  if (result == null) return null;
  return result.clamp(1, totalPages);
}

/// Subclass of [PdfTextSearchSession] that observes every page loaded during
/// the actual full-document search scan so we only report "no searchable text
/// layer" when 100% of pages were scanned and confirmed empty (zero sampling
/// false positives on hybrid PDFs).
class TrackingPdfTextSearchSession extends PdfTextSearchSession {
  TrackingPdfTextSearchSession(
    super.controller, {
    super.contextLength,
    super.useCompactText,
    super.onNavigateToMatch,
    this.loadOcrPage,
  });

  final Future<OcrPage?> Function(int pageNumber)? loadOcrPage;
  final _ocrOffsets = <int, ({bool full, int? crop})>{};

  /// Offset of the OCR part in search results. For a crop, preceding text
  /// belongs to the native layer and still uses ordinary selection anchors.
  int? ocrStart(int pageNumber, int start) {
    final offsets = _ocrOffsets[pageNumber];
    if (offsets == null) return null;
    final crop = offsets.crop;
    if (crop != null && start >= crop) return crop;
    return offsets.full ? 0 : null;
  }

  int _observedSessionId = -1;
  final Set<int> _observedPages = {};
  final Set<int> _pagesWithText = {};
  final Set<int> _pagesWithoutText = {};
  bool _observedNonEmptyText = false;

  Set<int> get pagesWithText => Set.unmodifiable(_pagesWithText);
  Set<int> get pagesWithoutText => Set.unmodifiable(_pagesWithoutText);

  void _syncObservationSession() {
    if (_observedSessionId != searchSession) {
      _observedSessionId = searchSession;
      _ocrOffsets.clear();
      _observedPages.clear();
      _pagesWithText.clear();
      _pagesWithoutText.clear();
      _observedNonEmptyText = false;
    }
  }

  bool get confirmedNoTextLayer {
    final total = totalPageCount ?? 0;
    return isSearchComplete &&
        total > 0 &&
        _observedSessionId == searchSession &&
        _observedPages.length == total &&
        !_observedNonEmptyText;
  }

  @override
  void resetTextSearch() {
    _observedPages.clear();
    _pagesWithText.clear();
    _pagesWithoutText.clear();
    _observedNonEmptyText = false;
    _observedSessionId = -1;
    _ocrOffsets.clear();
    super.resetTextSearch();
  }

  @override
  Future<String?> loadSearchText({required int pageNumber}) async {
    final sessionAtStart = searchSession;
    final native = await super.loadSearchText(pageNumber: pageNumber);
    if (native == null || searchSession != sessionAtStart) return null;
    final text = pdfSearchText(native, await loadOcrPage?.call(pageNumber));
    if (searchSession == sessionAtStart) {
      _syncObservationSession();
      _observedPages.add(pageNumber);
      if (text.trim().isNotEmpty) {
        _observedNonEmptyText = true;
        _pagesWithText.add(pageNumber);
        _pagesWithoutText.remove(pageNumber);
      } else {
        _pagesWithoutText.add(pageNumber);
        _pagesWithText.remove(pageNumber);
      }
    }
    return text;
  }

  @override
  Future<PdfPageText?> loadText({required int pageNumber}) async {
    final sessionAtStart = searchSession;
    final native = await super.loadText(pageNumber: pageNumber);
    if (native == null || searchSession != sessionAtStart) return null;
    final source = await loadOcrPage?.call(pageNumber);
    final document = controller?.document;
    if (document == null || searchSession != sessionAtStart) return null;
    final pageText =
        pdfSearchPage(native, source, document.pages[pageNumber - 1]);
    if (searchSession == sessionAtStart) {
      _syncObservationSession();
      if (!identical(pageText, native)) {
        final crop = source!.crop;
        _ocrOffsets[pageNumber] = (
          full: source.replaces(native.fullText),
          crop: crop == null || crop.text.trim().isEmpty
              ? null
              : pageText.fullText.length - crop.text.length,
        );
      }
      _observedPages.add(pageNumber);
      if (pageText.fullText.trim().isNotEmpty) {
        _observedNonEmptyText = true;
        _pagesWithText.add(pageNumber);
        _pagesWithoutText.remove(pageNumber);
      } else {
        _pagesWithoutText.add(pageNumber);
        _pagesWithText.remove(pageNumber);
      }
    }
    return pageText;
  }
}
