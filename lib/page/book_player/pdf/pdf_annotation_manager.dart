import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

enum PdfAnnotationResolveStatus {
  exact,
  reanchored,
  ambiguous,
  notFound,
  unsupportedCrossPage,
  noTextLayer,
  invalidAnchor,
}

class PdfTextSpanResolution {
  const PdfTextSpanResolution({
    required this.status,
    this.startOffset,
    this.endOffset,
  });

  final PdfAnnotationResolveStatus status;
  final int? startOffset;
  final int? endOffset;

  bool get isResolved =>
      (status == PdfAnnotationResolveStatus.exact ||
          status == PdfAnnotationResolveStatus.reanchored) &&
      startOffset != null &&
      endOffset != null &&
      endOffset! > startOffset!;
}

class PdfAnnotationResolution {
  const PdfAnnotationResolution({
    required this.status,
    this.note,
    this.pageNumber,
    this.startOffset,
    this.endOffset,
    this.rects = const [],
  });

  final PdfAnnotationResolveStatus status;
  final BookNote? note;
  final int? pageNumber;
  final int? startOffset;
  final int? endOffset;
  final List<PdfRect> rects;

  bool get isResolved =>
      (status == PdfAnnotationResolveStatus.exact ||
          status == PdfAnnotationResolveStatus.reanchored) &&
      rects.isNotEmpty;

  bool get reanchored => status == PdfAnnotationResolveStatus.reanchored;
}

class ResolvedPdfAnnotation {
  const ResolvedPdfAnnotation({
    required this.note,
    required this.rects,
    required this.reanchored,
    required this.status,
  });

  final BookNote note;
  final List<PdfRect> rects;
  final bool reanchored;
  final PdfAnnotationResolveStatus status;
}

/// Manages persistent PDF text annotations and active TTS sentence highlights.
///
/// Enforces key architectural constraints:
/// 1. All offset resolution uses UTF-16 code-unit indices `[start, end)`
///    (start inclusive, end exclusive) in `page.loadStructuredText().fullText`,
///    matching `pdfrx` native `PdfPageTextRange` indices 1:1.
/// 2. Visual rendering (`paintPage` / `hitTest`) and note jump
///    (`resolveLocationForJump`) share the EXACT same safe resolution pipeline.
/// 3. Phase 2 delivers verified single-page annotations first: cross-page
///    anchors are never blindly painted or jumped using unverified raw offsets.
/// 4. Safe re-anchoring: if stored offsets no longer match `note.content`,
///    re-anchor ONLY when there is a single unambiguous match on the page;
///    on ambiguity or mismatch, preserve the DB record without drawing on wrong
///    text and report a clear failure status to the caller.
/// 5. Concurrent `loadStructuredText()` calls for the same page are merged
///    (in-flight deduplication), cached in a bounded LRU (`maxCachedPages`),
///    and guarded by a monotonic generation token.
class PdfAnnotationManager extends ChangeNotifier {
  PdfAnnotationManager({this.maxCachedPages = 32});

  final int maxCachedPages;

  PdfDocument? _document;
  int _generation = 0;

  /// All text-selection annotation notes (`highlight` / `underline`) indexed by 1-based page.
  final Map<int, List<BookNote>> _notesByPage = {};

  /// Rectangular area annotations (`pdf-rect:v1:...`) indexed by 1-based page.
  /// Works on scanned / image-only PDFs with zero text layer.
  final Map<int, List<({BookNote note, PdfRegionAnchor region})>>
      _regionNotesByPage = {};
  final Map<String, BookNote> _notesByCfi = {};
  final Map<int, BookNote> _notesById = {};

  /// Bounded LRU cache of structured `PdfPageText` per page number.
  final LinkedHashMap<int, PdfPageText> _textCache = LinkedHashMap();
  final Map<int, Future<PdfPageText?>> _inFlightLoads = {};

  /// Cached multi-page verification results keyed by `note.cfi`, shared by
  /// both `paintPage` and `resolveLocationForJump`.
  final Map<String, PdfAnnotationResolveStatus> _crossPageStatusByCfi = {};
  final Set<String> _crossPageInFlight = {};
  static const int maxCrossPageSpan = 8;

  /// Resolved visual rects per page (invalidated per-page on edit).
  final Map<int, List<ResolvedPdfAnnotation>> _resolvedByPage = {};
  final Set<int> _unresolvedNoteIds = {};

  /// Active TTS sentence highlight (optional, transient).
  PdfSelectionAnchor? _ttsAnchor;
  List<PdfRect> _ttsResolvedRects = const [];
  int? _ttsResolvedPage;
  PdfAnnotationResolution? _passage;
  Timer? _passageTimer;

  bool get isDisposed => _disposed;
  bool _disposed = false;

  Set<int> get unresolvedNoteIds => Set.unmodifiable(_unresolvedNoteIds);

  BookNote? findNoteByCfi(String cfi) => _notesByCfi[cfi];

  void attachDocument(PdfDocument? document) {
    if (identical(_document, document)) return;
    _generation++;
    _document = document;
    _textCache.clear();
    _inFlightLoads.clear();
    _crossPageStatusByCfi.clear();
    _crossPageInFlight.clear();
    _resolvedByPage.clear();
    _unresolvedNoteIds.clear();
    _ttsResolvedRects = const [];
    _ttsResolvedPage = null;
    _passageTimer?.cancel();
    _passage = null;
    if (!_disposed) notifyListeners();
  }

  void setNotes(List<BookNote> notes) {
    _notesByPage.clear();
    _regionNotesByPage.clear();
    _notesByCfi.clear();
    _notesById.clear();
    _crossPageStatusByCfi.clear();
    _crossPageInFlight.clear();
    _resolvedByPage.clear();
    _unresolvedNoteIds.clear();

    for (final note in notes) {
      if (note.type == 'bookmark') continue;
      _indexNote(note);
    }
    if (!_disposed) notifyListeners();
  }

  void upsertNote(BookNote note) {
    if (note.type == 'bookmark') return;

    final affectedPages = <int>{};
    final existing =
        (note.id != null ? _notesById[note.id] : null) ?? _notesByCfi[note.cfi];
    if (existing != null) {
      _crossPageStatusByCfi.remove(existing.cfi);
      affectedPages.addAll(_unindexNote(existing));
    }

    _crossPageStatusByCfi.remove(note.cfi);
    affectedPages.addAll(_indexNote(note));
    for (final page in affectedPages) {
      _resolvedByPage.remove(page);
    }
    if (note.id != null) {
      _unresolvedNoteIds.remove(note.id);
    }
    if (!_disposed) notifyListeners();
  }

  void removeNoteByCfi(String cfi) {
    final existing = _notesByCfi[cfi];
    if (existing == null) return;
    _crossPageStatusByCfi.remove(cfi);
    final affectedPages = _unindexNote(existing);
    for (final page in affectedPages) {
      _resolvedByPage.remove(page);
    }
    if (existing.id != null) {
      _unresolvedNoteIds.remove(existing.id);
    }
    if (!_disposed) notifyListeners();
  }

  void removeNoteById(int id) {
    final existing = _notesById[id];
    if (existing == null) return;
    _crossPageStatusByCfi.remove(existing.cfi);
    final affectedPages = _unindexNote(existing);
    for (final page in affectedPages) {
      _resolvedByPage.remove(page);
    }
    _unresolvedNoteIds.remove(id);
    if (!_disposed) notifyListeners();
  }

  void setTtsHighlight(PdfSelectionAnchor? anchor) {
    _ttsAnchor = anchor;
    _ttsResolvedRects = const [];
    _ttsResolvedPage = null;
    if (anchor != null) {
      _ensurePageTextLoaded(anchor.startPage);
    }
    if (!_disposed) notifyListeners();
  }

  /// A citation is temporary and never enters the note or TTS collections.
  void showPassage(PdfAnnotationResolution resolution) {
    if (_disposed || !resolution.isResolved) return;
    _passageTimer?.cancel();
    _passage = resolution;
    _passageTimer = Timer(const Duration(seconds: 6), () {
      _passage = null;
      notifyListeners();
    });
    notifyListeners();
  }

  /// Fetches structured text for [pageNumber] (1-based) using the shared LRU cache
  /// and in-flight task deduplication.
  Future<PdfPageText?> loadPageStructuredText(int pageNumber) async {
    final doc = _document;
    if (doc == null || pageNumber < 1 || pageNumber > doc.pages.length) {
      return null;
    }

    final cached = _textCache.remove(pageNumber);
    if (cached != null) {
      _textCache[pageNumber] = cached; // refresh LRU recency
      return cached;
    }

    final existingFuture = _inFlightLoads[pageNumber];
    if (existingFuture != null) {
      return existingFuture;
    }

    final gen = _generation;
    final future = () async {
      try {
        final page = doc.pages[pageNumber - 1];
        final pageText = await page.loadStructuredText(ensureLoaded: true);
        if (_disposed || gen != _generation) return null;
        _putTextCache(pageNumber, pageText);
        _rebuildResolvedPage(pageNumber, pageText);
        if (!_disposed) notifyListeners();
        return pageText;
      } catch (_) {
        return null;
      } finally {
        if (gen == _generation) {
          _inFlightLoads.remove(pageNumber);
        }
      }
    }();

    _inFlightLoads[pageNumber] = future;
    return future;
  }

  /// Synchronous paint callback passed to `PdfViewerParams.pagePaintCallbacks`.
  void paintPage(ui.Canvas canvas, Rect pageRect, PdfPage page) {
    final pageNumber = page.pageNumber;
    final hasNotes = _notesByPage[pageNumber]?.isNotEmpty ?? false;
    final regionNotes = _regionNotesByPage[pageNumber];
    final hasRegions = regionNotes != null && regionNotes.isNotEmpty;
    final hasTts = _ttsAnchor != null && _ttsAnchor!.containsPage(pageNumber);
    if (_passage?.pageNumber == pageNumber) {
      final paint = Paint()..color = Colors.tealAccent.withValues(alpha: 0.4);
      for (final pdfRect in _passage!.rects) {
        canvas.drawRect(
          pdfRect.toRectInDocument(page: page, pageRect: pageRect),
          paint,
        );
      }
    }
    if (!hasNotes && !hasRegions && !hasTts) return;

    if (hasNotes && !_resolvedByPage.containsKey(pageNumber)) {
      final cachedText = _textCache[pageNumber];
      if (cachedText != null) {
        _rebuildResolvedPage(pageNumber, cachedText);
      } else {
        _ensurePageTextLoaded(pageNumber);
      }
    }

    if (hasTts && _ttsResolvedPage != pageNumber) {
      final cachedText = _textCache[pageNumber];
      if (cachedText != null) {
        _rebuildTtsForPage(pageNumber, cachedText);
      } else {
        _ensurePageTextLoaded(pageNumber);
      }
    }

    // Paint rectangular area annotations directly in page-layout coordinates
    // (works on 100% scanned / image-only PDFs with no text layer).
    if (hasRegions) {
      final borderWidth = (pageRect.height / 420.0).clamp(1.2, 2.5);
      for (final entry in regionNotes) {
        final r = entry.region;
        final rect = Rect.fromLTRB(
          pageRect.left + r.left * pageRect.width,
          pageRect.top + r.top * pageRect.height,
          pageRect.left + r.right * pageRect.width,
          pageRect.top + r.bottom * pageRect.height,
        );
        final baseColor = _parseHexColor(entry.note.color);
        final fillPaint = Paint()
          ..color = baseColor.withValues(alpha: 0.24)
          ..style = PaintingStyle.fill;
        final borderPaint = Paint()
          ..color = baseColor.withValues(alpha: 0.85)
          ..strokeWidth = borderWidth
          ..style = PaintingStyle.stroke;
        final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(3));
        canvas.drawRRect(rrect, fillPaint);
        canvas.drawRRect(rrect, borderPaint);
      }
    }

    final resolvedList = _resolvedByPage[pageNumber];
    if (resolvedList != null) {
      for (final item in resolvedList) {
        final baseColor = _parseHexColor(item.note.color);
        if (item.note.type == 'underline') {
          final paint = Paint()
            ..color = baseColor.withValues(alpha: 0.9)
            ..strokeWidth = (pageRect.height / 360.0).clamp(1.2, 3.0)
            ..style = PaintingStyle.stroke;
          for (final pdfRect in item.rects) {
            final rect =
                pdfRect.toRectInDocument(page: page, pageRect: pageRect);
            canvas.drawLine(
              Offset(rect.left, rect.bottom),
              Offset(rect.right, rect.bottom),
              paint,
            );
          }
        } else {
          final paint = Paint()
            ..color = baseColor.withValues(alpha: 0.34)
            ..style = PaintingStyle.fill;
          for (final pdfRect in item.rects) {
            final rect =
                pdfRect.toRectInDocument(page: page, pageRect: pageRect);
            canvas.drawRRect(
              RRect.fromRectAndRadius(rect, const Radius.circular(2)),
              paint,
            );
          }
        }
      }
    }

    if (hasTts &&
        _ttsResolvedPage == pageNumber &&
        _ttsResolvedRects.isNotEmpty) {
      final ttsPaint = Paint()
        ..color = Colors.amber.withValues(alpha: 0.38)
        ..style = PaintingStyle.fill;
      for (final pdfRect in _ttsResolvedRects) {
        final rect = pdfRect.toRectInDocument(page: page, pageRect: pageRect);
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(2)),
          ttsPaint,
        );
      }
    }
  }

  /// Hit-tests persistent annotations at [pdfPoint] (in PDF page coordinates)
  /// and optionally [normalizedPagePoint] (`[0..1] x [0..1]`, top-left origin)
  /// for scanned-PDF region annotations.
  ResolvedPdfAnnotation? hitTest(
    int pageNumber,
    PdfPoint pdfPoint, {
    Offset? normalizedPagePoint,
  }) {
    if (normalizedPagePoint != null) {
      final regions = _regionNotesByPage[pageNumber];
      if (regions != null && regions.isNotEmpty) {
        const margin = 0.008;
        for (int i = regions.length - 1; i >= 0; i--) {
          final entry = regions[i];
          final r = entry.region;
          if (normalizedPagePoint.dx >= r.left - margin &&
              normalizedPagePoint.dx <= r.right + margin &&
              normalizedPagePoint.dy >= r.top - margin &&
              normalizedPagePoint.dy <= r.bottom + margin) {
            return ResolvedPdfAnnotation(
              note: entry.note,
              rects: const [],
              reanchored: false,
              status: PdfAnnotationResolveStatus.exact,
            );
          }
        }
      }
    }

    final resolvedList = _resolvedByPage[pageNumber];
    if (resolvedList == null || resolvedList.isEmpty) return null;
    for (int i = resolvedList.length - 1; i >= 0; i--) {
      final item = resolvedList[i];
      for (final rect in item.rects) {
        if (rect.containsPoint(pdfPoint, margin: 3.0)) {
          return item;
        }
      }
    }
    return null;
  }

  /// Resolves the first bounding [PdfRect] for a live transient [anchor]
  /// (used by TTS sentence auto-scroll). Strictly validates UTF-16 bounds.
  Future<PdfRect?> resolveFirstRectForAnchor(PdfSelectionAnchor anchor) async {
    if (!anchor.isSinglePage) return null;
    final pageText = await loadPageStructuredText(anchor.startPage);
    if (pageText == null || pageText.fullText.isEmpty) return null;
    final len = pageText.fullText.length;
    if (anchor.startOffset < 0 ||
        anchor.endOffset <= anchor.startOffset ||
        anchor.endOffset > len) {
      return null;
    }
    final rects = _computeRectsForRange(
      pageText,
      anchor.startOffset,
      anchor.endOffset,
    );
    return rects.isEmpty ? null : rects.first;
  }

  /// Unified safe resolution entry point shared by note jumps and targeted
  /// opens (`widget.cfi`).
  ///
  /// Uses the exact same verification & single-unambiguous-match re-anchoring
  /// logic as [paintPage], so jumping to a stale or ambiguous note never
  /// scrolls to wrong offsets and surfaces a clear status instead.
  Future<PdfAnnotationResolution> resolveLocationForJump(
    String location, {
    BookNote? note,
    String? expectedContent,
  }) async {
    final maxPage = _document?.pages.length;
    final matchedNote = note ?? _notesByCfi[location];

    // Rectangular area annotation (scanned / image-only PDFs) needs no text layer.
    final region = PdfLocator.decodeRegionAnchor(location, maxPage: maxPage);
    if (region != null) {
      final doc = _document;
      if (doc == null || region.pageNumber > doc.pages.length) {
        return PdfAnnotationResolution(
          status: PdfAnnotationResolveStatus.exact,
          note: matchedNote,
          pageNumber: region.pageNumber,
        );
      }
      final page = doc.pages[region.pageNumber - 1];
      final localRect = Rect.fromLTRB(
        region.left * page.width,
        region.top * page.height,
        region.right * page.width,
        region.bottom * page.height,
      );
      final pdfRect = localRect.toPdfRect(
        page: page,
        scaledPageSize: Size(page.width, page.height),
      );
      return PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.exact,
        note: matchedNote,
        pageNumber: region.pageNumber,
        rects: [pdfRect],
      );
    }

    final anchor = PdfLocator.decodeSelectionAnchor(location, maxPage: maxPage);
    if (anchor == null) {
      return const PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.invalidAnchor,
      );
    }
    if (!anchor.isSinglePage) {
      if (anchor.endPage - anchor.startPage + 1 > maxCrossPageSpan) {
        return PdfAnnotationResolution(
          status: PdfAnnotationResolveStatus.unsupportedCrossPage,
          note: matchedNote,
          pageNumber: anchor.startPage,
        );
      }

      final pageTexts = <PdfPageText>[];
      for (int p = anchor.startPage; p <= anchor.endPage; p++) {
        final pt = await loadPageStructuredText(p);
        if (pt == null) {
          return PdfAnnotationResolution(
            status: PdfAnnotationResolveStatus.noTextLayer,
            note: matchedNote,
            pageNumber: anchor.startPage,
          );
        }
        pageTexts.add(pt);
      }

      final expected = expectedContent ?? matchedNote?.content;
      if (expected != null) {
        final verifiedStatus = verifyCrossPageText(
          pageFullTexts: pageTexts.map((t) => t.fullText).toList(),
          startOffset: anchor.startOffset,
          endOffset: anchor.endOffset,
          expectedContent: expected,
        );
        if (matchedNote != null && expectedContent == null) {
          _crossPageStatusByCfi[matchedNote.cfi] = verifiedStatus;
          for (int p = anchor.startPage; p <= anchor.endPage; p++) {
            _resolvedByPage.remove(p);
          }
        }
        if (verifiedStatus != PdfAnnotationResolveStatus.exact) {
          return PdfAnnotationResolution(
            status: verifiedStatus,
            note: matchedNote,
            pageNumber: anchor.startPage,
          );
        }
      }

      final firstPageText = pageTexts.first;
      final rects = _computeRectsForRange(
        firstPageText,
        anchor.startOffset,
        firstPageText.fullText.length,
      );
      if (rects.isEmpty) {
        return PdfAnnotationResolution(
          status: PdfAnnotationResolveStatus.notFound,
          note: matchedNote,
          pageNumber: anchor.startPage,
        );
      }
      return PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.exact,
        note: matchedNote,
        pageNumber: anchor.startPage,
        startOffset: anchor.startOffset,
        endOffset: firstPageText.fullText.length,
        rects: rects,
      );
    }

    final pageText = await loadPageStructuredText(anchor.startPage);
    if (pageText == null || pageText.fullText.trim().isEmpty) {
      return PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.noTextLayer,
        note: matchedNote,
        pageNumber: anchor.startPage,
      );
    }

    return _resolveSinglePage(
      anchor,
      pageText,
      note: matchedNote,
      expectedContent: expectedContent,
    );
  }

  /// Pure-Dart multi-page verification helper for cross-page annotations.
  ///
  /// Concatenates the exact UTF-16 slices across `startPage..endPage` and
  /// checks normalized equality against [expectedContent] so cross-page
  /// highlights are NEVER blindly painted using unverified raw offsets.
  static PdfAnnotationResolveStatus verifyCrossPageText({
    required List<String> pageFullTexts,
    required int startOffset,
    required int endOffset,
    required String expectedContent,
  }) {
    if (pageFullTexts.length < 2) {
      return PdfAnnotationResolveStatus.invalidAnchor;
    }
    final first = pageFullTexts.first;
    final last = pageFullTexts.last;
    if (first.trim().isEmpty && last.trim().isEmpty) {
      return PdfAnnotationResolveStatus.noTextLayer;
    }
    if (startOffset < 0 ||
        startOffset > first.length ||
        endOffset < 0 ||
        endOffset > last.length) {
      return PdfAnnotationResolveStatus.notFound;
    }

    final parts = <String>[
      first.substring(startOffset),
      for (int i = 1; i < pageFullTexts.length - 1; i++) pageFullTexts[i],
      last.substring(0, endOffset),
    ];
    final combined = parts.join(' ');
    if (_textsMatch(combined, expectedContent)) {
      return PdfAnnotationResolveStatus.exact;
    }
    return PdfAnnotationResolveStatus.notFound;
  }

  /// Pure-Dart single-page UTF-16 `[startOffset, endOffset)` verification and
  /// safe unique-match re-anchoring helper.
  ///
  /// - [startOffset] is inclusive, [endOffset] is exclusive in [fullText].
  /// - If stored range matches [expectedContent] (whitespace-normalized),
  ///   returns [PdfAnnotationResolveStatus.exact].
  /// - Otherwise searches [fullText] for [expectedContent]:
  ///   - Exactly 1 match -> [PdfAnnotationResolveStatus.reanchored].
  ///   - >= 2 matches -> [PdfAnnotationResolveStatus.ambiguous] (refuse to guess).
  ///   - 0 matches -> [PdfAnnotationResolveStatus.notFound].
  static PdfTextSpanResolution resolveSinglePageTextSpan({
    required String fullText,
    required int startOffset,
    required int endOffset,
    required String expectedContent,
  }) {
    if (fullText.trim().isEmpty) {
      return const PdfTextSpanResolution(
        status: PdfAnnotationResolveStatus.noTextLayer,
      );
    }

    final normExpected = _normalizeWhitespace(expectedContent);

    if (startOffset >= 0 &&
        endOffset > startOffset &&
        endOffset <= fullText.length) {
      final slice = fullText.substring(startOffset, endOffset);
      if (normExpected.isEmpty || _textsMatch(slice, expectedContent)) {
        return PdfTextSpanResolution(
          status: PdfAnnotationResolveStatus.exact,
          startOffset: startOffset,
          endOffset: endOffset,
        );
      }
    }

    if (normExpected.isEmpty) {
      return const PdfTextSpanResolution(
        status: PdfAnnotationResolveStatus.notFound,
      );
    }

    final matchResult = _findUniqueNormalizedMatch(fullText, normExpected);
    switch (matchResult.kind) {
      case _MatchSearchKind.unique:
        return PdfTextSpanResolution(
          status: PdfAnnotationResolveStatus.reanchored,
          startOffset: matchResult.start,
          endOffset: matchResult.end,
        );
      case _MatchSearchKind.ambiguous:
        return const PdfTextSpanResolution(
          status: PdfAnnotationResolveStatus.ambiguous,
        );
      case _MatchSearchKind.notFound:
        return const PdfTextSpanResolution(
          status: PdfAnnotationResolveStatus.notFound,
        );
    }
  }

  void _ensurePageTextLoaded(int pageNumber) {
    if (_inFlightLoads.containsKey(pageNumber)) return;
    loadPageStructuredText(pageNumber);
  }

  void _putTextCache(int pageNumber, PdfPageText text) {
    _textCache.remove(pageNumber);
    _textCache[pageNumber] = text;
    while (_textCache.length > maxCachedPages) {
      _textCache.remove(_textCache.keys.first);
    }
  }

  void _rebuildResolvedPage(int pageNumber, PdfPageText pageText) {
    final notes = _notesByPage[pageNumber];
    if (notes != null && notes.isNotEmpty) {
      final resolved = <ResolvedPdfAnnotation>[];
      for (final note in notes) {
        final anchor = PdfLocator.decodeSelectionAnchor(note.cfi);
        if (anchor == null || !anchor.containsPage(pageNumber)) continue;

        final res = _resolveNoteOnPage(note, anchor, pageNumber, pageText);
        if (res.isResolved) {
          resolved.add(
            ResolvedPdfAnnotation(
              note: note,
              rects: res.rects,
              reanchored: res.reanchored,
              status: res.status,
            ),
          );
          if (note.id != null) _unresolvedNoteIds.remove(note.id);
        } else if (note.id != null) {
          _unresolvedNoteIds.add(note.id!);
        }
      }
      _resolvedByPage[pageNumber] = resolved;
    } else {
      _resolvedByPage.remove(pageNumber);
    }

    if (_ttsAnchor != null && _ttsAnchor!.containsPage(pageNumber)) {
      _rebuildTtsForPage(pageNumber, pageText);
    }
  }

  void _rebuildTtsForPage(int pageNumber, PdfPageText pageText) {
    final anchor = _ttsAnchor;
    if (anchor == null || !anchor.containsPage(pageNumber)) return;
    final start = pageNumber == anchor.startPage ? anchor.startOffset : 0;
    final end = pageNumber == anchor.endPage
        ? anchor.endOffset
        : pageText.fullText.length;
    _ttsResolvedRects = _computeRectsForRange(pageText, start, end);
    _ttsResolvedPage = pageNumber;
  }

  void _ensureCrossPageVerified(BookNote note, PdfSelectionAnchor anchor) {
    if (_crossPageStatusByCfi.containsKey(note.cfi) ||
        _crossPageInFlight.contains(note.cfi)) {
      return;
    }
    if (anchor.endPage - anchor.startPage + 1 > maxCrossPageSpan) {
      _crossPageStatusByCfi[note.cfi] =
          PdfAnnotationResolveStatus.unsupportedCrossPage;
      return;
    }
    final gen = _generation;
    _crossPageInFlight.add(note.cfi);
    () async {
      try {
        final fullTexts = <String>[];
        for (int p = anchor.startPage; p <= anchor.endPage; p++) {
          final pt = await loadPageStructuredText(p);
          if (_disposed || gen != _generation) return;
          if (pt == null) {
            _crossPageStatusByCfi[note.cfi] =
                PdfAnnotationResolveStatus.noTextLayer;
            return;
          }
          fullTexts.add(pt.fullText);
        }
        final status = verifyCrossPageText(
          pageFullTexts: fullTexts,
          startOffset: anchor.startOffset,
          endOffset: anchor.endOffset,
          expectedContent: note.content,
        );
        if (_disposed || gen != _generation) return;
        _crossPageStatusByCfi[note.cfi] = status;
        for (int p = anchor.startPage; p <= anchor.endPage; p++) {
          _resolvedByPage.remove(p);
        }
        if (!_disposed) notifyListeners();
      } finally {
        if (gen == _generation) {
          _crossPageInFlight.remove(note.cfi);
        }
      }
    }();
  }

  PdfAnnotationResolution _resolveNoteOnPage(
    BookNote note,
    PdfSelectionAnchor anchor,
    int pageNumber,
    PdfPageText pageText,
  ) {
    if (!anchor.isSinglePage) {
      final cachedStatus = _crossPageStatusByCfi[note.cfi];
      if (cachedStatus == null) {
        _ensureCrossPageVerified(note, anchor);
        return PdfAnnotationResolution(
          status: PdfAnnotationResolveStatus.notFound,
          note: note,
          pageNumber: pageNumber,
        );
      }
      if (cachedStatus != PdfAnnotationResolveStatus.exact) {
        return PdfAnnotationResolution(
          status: cachedStatus,
          note: note,
          pageNumber: pageNumber,
        );
      }

      final start = pageNumber == anchor.startPage ? anchor.startOffset : 0;
      final end = pageNumber == anchor.endPage
          ? anchor.endOffset
          : pageText.fullText.length;
      final rects = _computeRectsForRange(pageText, start, end);
      if (rects.isEmpty) {
        return PdfAnnotationResolution(
          status: PdfAnnotationResolveStatus.notFound,
          note: note,
          pageNumber: pageNumber,
        );
      }
      return PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.exact,
        note: note,
        pageNumber: pageNumber,
        startOffset: start,
        endOffset: end,
        rects: rects,
      );
    }

    return _resolveSinglePage(anchor, pageText, note: note);
  }

  PdfAnnotationResolution _resolveSinglePage(
    PdfSelectionAnchor anchor,
    PdfPageText pageText, {
    BookNote? note,
    String? expectedContent,
  }) {
    final pageNumber = anchor.startPage;
    final span = resolveSinglePageTextSpan(
      fullText: pageText.fullText,
      startOffset: anchor.startOffset,
      endOffset: anchor.endOffset,
      expectedContent: expectedContent ?? note?.content ?? '',
    );

    if (!span.isResolved) {
      return PdfAnnotationResolution(
        status: span.status,
        note: note,
        pageNumber: pageNumber,
      );
    }

    final rects = _computeRectsForRange(
      pageText,
      span.startOffset!,
      span.endOffset!,
    );
    if (rects.isEmpty) {
      return PdfAnnotationResolution(
        status: PdfAnnotationResolveStatus.notFound,
        note: note,
        pageNumber: pageNumber,
      );
    }

    return PdfAnnotationResolution(
      status: span.status,
      note: note,
      pageNumber: pageNumber,
      startOffset: span.startOffset,
      endOffset: span.endOffset,
      rects: rects,
    );
  }

  List<PdfRect> _computeRectsForRange(
    PdfPageText pageText,
    int start,
    int end,
  ) {
    final len = pageText.fullText.length;
    if (len == 0) return const [];
    final safeStart = start.clamp(0, len);
    final safeEnd = end.clamp(safeStart, len);
    if (safeEnd <= safeStart) return const [];

    final range = PdfPageTextRange(
      pageText: pageText,
      start: safeStart,
      end: safeEnd,
    );
    if (pageText.fragments.isEmpty) {
      final bounds = range.bounds;
      return bounds.isEmpty ? const [] : [bounds];
    }

    final rects = <PdfRect>[];
    for (final frag in range.enumerateFragmentBoundingRects()) {
      final bounds = frag.bounds;
      if (bounds.isNotEmpty) {
        rects.add(bounds);
      }
    }
    return rects;
  }

  Set<int> _indexNote(BookNote note) {
    final pages = <int>{};
    final region = PdfLocator.decodeRegionAnchor(note.cfi);
    if (region != null) {
      _notesByCfi[note.cfi] = note;
      if (note.id != null) _notesById[note.id!] = note;
      _regionNotesByPage
          .putIfAbsent(region.pageNumber, () => [])
          .add((note: note, region: region));
      pages.add(region.pageNumber);
      return pages;
    }

    final anchor = PdfLocator.decodeSelectionAnchor(note.cfi);
    if (anchor == null) return pages;

    _notesByCfi[note.cfi] = note;
    if (note.id != null) _notesById[note.id!] = note;

    for (int p = anchor.startPage; p <= anchor.endPage; p++) {
      _notesByPage.putIfAbsent(p, () => <BookNote>[]).add(note);
      pages.add(p);
    }
    return pages;
  }

  Set<int> _unindexNote(BookNote note) {
    final pages = <int>{};
    _notesByCfi.remove(note.cfi);
    if (note.id != null) _notesById[note.id!] == note
        ? _notesById.remove(note.id)
        : null;

    final region = PdfLocator.decodeRegionAnchor(note.cfi);
    if (region != null) {
      final list = _regionNotesByPage[region.pageNumber];
      if (list != null) {
        list.removeWhere(
          (e) =>
              (note.id != null && e.note.id == note.id) ||
              e.note.cfi == note.cfi,
        );
        if (list.isEmpty) _regionNotesByPage.remove(region.pageNumber);
      }
      pages.add(region.pageNumber);
      return pages;
    }

    final anchor = PdfLocator.decodeSelectionAnchor(note.cfi);
    if (anchor == null) return pages;

    for (int p = anchor.startPage; p <= anchor.endPage; p++) {
      final list = _notesByPage[p];
      if (list != null) {
        list.removeWhere(
          (n) => (note.id != null && n.id == note.id) || n.cfi == note.cfi,
        );
        if (list.isEmpty) _notesByPage.remove(p);
      }
      pages.add(p);
    }
    return pages;
  }

  static bool _textsMatch(String a, String b) {
    final normA = _normalizeWhitespace(a);
    final normB = _normalizeWhitespace(b);
    if (normA.isEmpty || normB.isEmpty) return false;
    return normA == normB;
  }

  static String _normalizeWhitespace(String input) =>
      input.replaceAll(RegExp(r'\s+'), ' ').trim();

  static _NormalizedMatchResult _findUniqueNormalizedMatch(
    String haystack,
    String normNeedle,
  ) {
    if (normNeedle.isEmpty) {
      return const _NormalizedMatchResult(_MatchSearchKind.notFound);
    }

    final buf = StringBuffer();
    final mapToOrig = <int>[];
    bool prevWasSpace = true;
    for (int i = 0; i < haystack.length; i++) {
      final ch = haystack[i];
      final isWs = ch.trim().isEmpty;
      if (isWs) {
        if (!prevWasSpace) {
          buf.write(' ');
          mapToOrig.add(i);
          prevWasSpace = true;
        }
      } else {
        buf.write(ch);
        mapToOrig.add(i);
        prevWasSpace = false;
      }
    }

    final normHay = buf.toString();
    final first = normHay.indexOf(normNeedle);
    if (first < 0) {
      return const _NormalizedMatchResult(_MatchSearchKind.notFound);
    }
    final second = normHay.indexOf(normNeedle, first + 1);
    if (second >= 0) {
      return const _NormalizedMatchResult(_MatchSearchKind.ambiguous);
    }

    final origStart = mapToOrig[first];
    final lastNormIdx = first + normNeedle.length - 1;
    if (lastNormIdx >= mapToOrig.length) {
      return const _NormalizedMatchResult(_MatchSearchKind.notFound);
    }
    final origEnd =
        (mapToOrig[lastNormIdx] + 1).clamp(origStart + 1, haystack.length);
    return _NormalizedMatchResult(
      _MatchSearchKind.unique,
      start: origStart,
      end: origEnd,
    );
  }

  static Color _parseHexColor(String hex) {
    final cleaned = hex.trim().replaceFirst('#', '');
    final parsed = int.tryParse(cleaned, radix: 16);
    if (parsed == null) return const Color(0xFFFFD700);
    if (cleaned.length == 6) return Color(0xFF000000 | parsed);
    return Color(parsed);
  }

  @override
  void dispose() {
    _disposed = true;
    _passageTimer?.cancel();
    _generation++;
    _document = null;
    _textCache.clear();
    _inFlightLoads.clear();
    _crossPageStatusByCfi.clear();
    _crossPageInFlight.clear();
    _resolvedByPage.clear();
    super.dispose();
  }
}

enum _MatchSearchKind { unique, ambiguous, notFound }

class _NormalizedMatchResult {
  const _NormalizedMatchResult(this.kind, {this.start, this.end});

  final _MatchSearchKind kind;
  final int? start;
  final int? end;
}
