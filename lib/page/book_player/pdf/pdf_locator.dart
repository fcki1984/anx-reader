/// Location encoding, decoding, and ordering utilities for native PDF reading.
///
/// Design constraints:
/// 1. Page-level reading progress (`tb_books.last_read_position`) and page-level
///    bookmarks (`tb_notes.cfi` with `type = 'bookmark'`) continue using the
///    legacy foliate-js `fake.fromIndex` format: `epubcfi(/6/<N>)` where
///    `N = pageNumber * 2` (1-based). This keeps imported positions and
///    bookmarks usable without a database migration.
/// 2. Runtime TOC destinations use `pdf-dest:p=<page>[&y=<y>]`.
/// 3. Persistent text annotations (Phase 2) use structured-text offsets:
///    - Single page: `pdf-sel:v1:p=<page>&s=<start>&e=<end>`
///    - Cross-page:  `pdf-sel:v1:p=<startPage>&s=<start>&ep=<endPage>&e=<end>`
library;

class PdfDestLocation {
  const PdfDestLocation({
    required this.pageNumber,
    this.normalizedY,
  });

  /// 1-based PDF page number.
  final int pageNumber;

  /// Optional normalized vertical offset within the page in `[0.0, 1.0]`.
  final double? normalizedY;

  @override
  bool operator ==(Object other) =>
      other is PdfDestLocation &&
      other.pageNumber == pageNumber &&
      other.normalizedY == normalizedY;

  @override
  int get hashCode => Object.hash(pageNumber, normalizedY);

  @override
  String toString() =>
      'PdfDestLocation(pageNumber: $pageNumber, normalizedY: $normalizedY)';
}

class PdfSelectionAnchor {
  const PdfSelectionAnchor({
    required this.startPage,
    required this.startOffset,
    required this.endPage,
    required this.endOffset,
  });

  /// 1-based start page number.
  final int startPage;

  /// 0-based inclusive character offset in `PdfPageText.fullText`
  /// (from `page.loadStructuredText()`).
  final int startOffset;

  /// 1-based end page number (>= [startPage]).
  final int endPage;

  /// 0-based exclusive character offset in `endPage`'s structured `fullText`.
  final int endOffset;

  bool get isSinglePage => startPage == endPage;

  bool containsPage(int pageNumber) =>
      pageNumber >= startPage && pageNumber <= endPage;

  @override
  bool operator ==(Object other) =>
      other is PdfSelectionAnchor &&
      other.startPage == startPage &&
      other.startOffset == startOffset &&
      other.endPage == endPage &&
      other.endOffset == endOffset;

  @override
  int get hashCode => Object.hash(startPage, startOffset, endPage, endOffset);

  @override
  String toString() =>
      'PdfSelectionAnchor(p$startPage:$startOffset -> p$endPage:$endOffset)';
}

/// Normalized rectangular region anchor on a single PDF page (`[0.0, 1.0]`
/// in top-left page-layout coordinates), enabling persistent area highlights
/// and notes on scanned / image-only PDFs without a text layer.
class PdfRegionAnchor {
  const PdfRegionAnchor({
    required this.pageNumber,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  final int pageNumber;
  final double left;
  final double top;
  final double right;
  final double bottom;

  @override
  bool operator ==(Object other) =>
      other is PdfRegionAnchor &&
      other.pageNumber == pageNumber &&
      (other.left - left).abs() < 0.0005 &&
      (other.top - top).abs() < 0.0005 &&
      (other.right - right).abs() < 0.0005 &&
      (other.bottom - bottom).abs() < 0.0005;

  @override
  int get hashCode => Object.hash(
        pageNumber,
        (left * 1000).round(),
        (top * 1000).round(),
        (right * 1000).round(),
        (bottom * 1000).round(),
      );

  @override
  String toString() =>
      'PdfRegionAnchor(p$pageNumber: $left,$top -> $right,$bottom)';
}

class PdfLocator {
  const PdfLocator._();

  static const String destPrefix = 'pdf-dest:';
  static const String selectionPrefix = 'pdf-sel:v1:';
  static const String regionPrefix = 'pdf-rect:v1:';

  /// Matches `epubcfi(/6/2)`, `epubcfi(/6/24)`, or legacy forms with `!` suffix.
  static final RegExp _legacyPageCfiRegExp =
      RegExp(r'^epubcfi\(/6/(\d+)(?:!.*)?\)$');

  /// Encodes a 1-based [pageNumber] into legacy-compatible `epubcfi(/6/<N>)`.
  static String encodePageCfi(int pageNumber) {
    assert(pageNumber >= 1, 'PDF page number must be >= 1');
    final safePage = pageNumber < 1 ? 1 : pageNumber;
    return 'epubcfi(/6/${safePage * 2})';
  }

  /// Decodes `epubcfi(/6/<N>)` into a 1-based page number.
  ///
  /// Returns `null` if [raw] is not a valid even-step page CFI (`N >= 2`).
  /// When [maxPage] is provided and > 0, clamps the resolved page to `[1, maxPage]`.
  static int? decodePageCfi(String raw, {int? maxPage}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final match = _legacyPageCfiRegExp.firstMatch(trimmed);
    if (match == null) return null;

    final step = int.tryParse(match.group(1)!);
    if (step == null || step < 2 || step.isOdd) return null;

    final page = step ~/ 2;
    if (maxPage != null && maxPage > 0) {
      return page.clamp(1, maxPage);
    }
    return page;
  }

  /// Encodes a runtime TOC / internal link destination.
  static String encodeDestHref(int pageNumber, {double? normalizedY}) {
    final safePage = pageNumber < 1 ? 1 : pageNumber;
    if (normalizedY != null && normalizedY.isFinite) {
      final y = normalizedY.clamp(0.0, 1.0).toStringAsFixed(4);
      return '${destPrefix}p=$safePage&y=$y';
    }
    return '${destPrefix}p=$safePage';
  }

  /// Decodes a runtime destination href (`pdf-dest:p=...`).
  static PdfDestLocation? decodeDestHref(String raw, {int? maxPage}) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith(destPrefix)) return null;
    final params = _parseQuery(trimmed.substring(destPrefix.length));
    final page = int.tryParse(params['p'] ?? '');
    if (page == null || page < 1) return null;
    final rawY = params['y'] != null ? double.tryParse(params['y']!) : null;
    final resolvedPage =
        (maxPage != null && maxPage > 0) ? page.clamp(1, maxPage) : page;
    return PdfDestLocation(
      pageNumber: resolvedPage,
      normalizedY: rawY?.clamp(0.0, 1.0),
    );
  }

  /// OCR offsets refer to the stored lines, never to the native text layer.
  /// Clients without OCR support can still open the physical page.
  static String encodeOcrAnchor(int page, int start, int end,
          {required bool partial}) =>
      '${encodeDestHref(page)}&ocr=$start,$end&partial=${partial ? 1 : 0}';

  static ({int page, int start, int end, bool partial})? decodeOcrAnchor(
      String raw,
      {int? maxPage}) {
    final match = _ocr.firstMatch(raw);
    if (match == null) return null;
    final page = int.tryParse(match[1]!);
    final start = int.tryParse(match[2]!);
    final end = int.tryParse(match[3]!);
    if (page == null ||
        start == null ||
        end == null ||
        start >= end ||
        (maxPage != null && page > maxPage)) return null;
    return (page: page, start: start, end: end, partial: match[4] == '1');
  }

  static final _ocr =
      RegExp(r'^pdf-dest:p=([1-9]\d*)&ocr=(\d+),(\d+)&partial=([01])$');

  /// Encodes a structured-text selection anchor for persistent annotations or search hits.
  static String encodeSelectionAnchor({
    required int startPage,
    required int startOffset,
    int? endPage,
    required int endOffset,
  }) {
    var sp = startPage < 1 ? 1 : startPage;
    var ep = (endPage ?? startPage);
    if (ep < 1) ep = sp;
    var so = startOffset < 0 ? 0 : startOffset;
    var eo = endOffset < 0 ? 0 : endOffset;

    if (ep < sp || (ep == sp && eo < so)) {
      final tmpP = sp;
      sp = ep;
      ep = tmpP;
      final tmpO = so;
      so = eo;
      eo = tmpO;
    }

    if (sp == ep) {
      return '${selectionPrefix}p=$sp&s=$so&e=$eo';
    }
    return '${selectionPrefix}p=$sp&s=$so&ep=$ep&e=$eo';
  }

  /// Decodes a structured-text selection anchor (`pdf-sel:v1:...`).
  static PdfSelectionAnchor? decodeSelectionAnchor(String raw, {int? maxPage}) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith(selectionPrefix)) return null;
    final params = _parseQuery(trimmed.substring(selectionPrefix.length));
    final startPage = int.tryParse(params['p'] ?? '');
    final startOffset = int.tryParse(params['s'] ?? '');
    final endOffset = int.tryParse(params['e'] ?? '');
    if (startPage == null ||
        startOffset == null ||
        endOffset == null ||
        startPage < 1 ||
        startOffset < 0 ||
        endOffset < 0) {
      return null;
    }
    final endPage =
        params['ep'] != null ? int.tryParse(params['ep']!) : startPage;
    if (endPage == null || endPage < startPage) return null;
    if (startPage == endPage && endOffset <= startOffset) return null;

    if (maxPage != null && maxPage > 0) {
      if (startPage > maxPage || endPage > maxPage) {
        return null;
      }
    }

    return PdfSelectionAnchor(
      startPage: startPage,
      startOffset: startOffset,
      endPage: endPage,
      endOffset: endOffset,
    );
  }

  /// Encodes a normalized rectangular area anchor (`pdf-rect:v1:p=<p>&r=l,t,r,b`)
  /// for scanned / image-only PDF annotations.
  static String encodeRegionAnchor({
    required int pageNumber,
    required double left,
    required double top,
    required double right,
    required double bottom,
  }) {
    final safePage = pageNumber < 1 ? 1 : pageNumber;
    var l = left.clamp(0.0, 1.0);
    var r = right.clamp(0.0, 1.0);
    var t = top.clamp(0.0, 1.0);
    var b = bottom.clamp(0.0, 1.0);
    if (r < l) {
      final tmp = l;
      l = r;
      r = tmp;
    }
    if (b < t) {
      final tmp = t;
      t = b;
      b = tmp;
    }
    return '${regionPrefix}p=$safePage&r='
        '${l.toStringAsFixed(4)},${t.toStringAsFixed(4)},'
        '${r.toStringAsFixed(4)},${b.toStringAsFixed(4)}';
  }

  /// Decodes a rectangular area anchor (`pdf-rect:v1:...`).
  static PdfRegionAnchor? decodeRegionAnchor(String raw, {int? maxPage}) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith(regionPrefix)) return null;
    final params = _parseQuery(trimmed.substring(regionPrefix.length));
    final page = int.tryParse(params['p'] ?? '');
    final rectParts = (params['r'] ?? '').split(',');
    if (page == null || page < 1 || rectParts.length != 4) return null;
    if (maxPage != null && maxPage > 0 && page > maxPage) return null;

    final l = double.tryParse(rectParts[0]);
    final t = double.tryParse(rectParts[1]);
    final r = double.tryParse(rectParts[2]);
    final b = double.tryParse(rectParts[3]);
    if (l == null || t == null || r == null || b == null) return null;
    if (r <= l || b <= t) return null;
    if (l < 0 || t < 0 || r > 1 || b > 1) return null;

    return PdfRegionAnchor(
      pageNumber: page,
      left: l,
      top: t,
      right: r,
      bottom: b,
    );
  }

  /// Resolves a 1-based page number from any supported PDF location string:
  /// `pdf-sel:v1:...`, `pdf-rect:v1:...`, `pdf-dest:...`, or `epubcfi(/6/<N>)`.
  static int? extractPageNumber(String raw, {int? maxPage}) {
    final sel = decodeSelectionAnchor(raw, maxPage: maxPage);
    if (sel != null) return sel.startPage;

    final region = decodeRegionAnchor(raw, maxPage: maxPage);
    if (region != null) return region.pageNumber;

    final dest = decodeDestHref(raw, maxPage: maxPage);
    if (dest != null) return dest.pageNumber;

    return decodePageCfi(raw, maxPage: maxPage);
  }

  /// Whether [raw] uses a PDF-specific prefix (`pdf-sel:v1:`, `pdf-rect:v1:`, or `pdf-dest:`).
  static bool isPdfSpecificLocation(String raw) {
    final trimmed = raw.trim();
    return trimmed.startsWith(selectionPrefix) ||
        trimmed.startsWith(regionPrefix) ||
        trimmed.startsWith(destPrefix);
  }

  /// Compares two PDF locations in reading order:
  /// primary key = 1-based page number, secondary key = in-page offset.
  ///
  /// Returns `null` if neither [a] nor [b] can be resolved as a PDF location.
  static int? compareReadingOrder(String a, String b) {
    final keyA = _sortKey(a);
    final keyB = _sortKey(b);
    if (keyA == null || keyB == null) return null;

    final pageCmp = keyA.$1.compareTo(keyB.$1);
    if (pageCmp != 0) return pageCmp;
    final startCmp = keyA.$2.compareTo(keyB.$2);
    if (startCmp != 0) return startCmp;
    return keyA.$3.compareTo(keyB.$3);
  }

  static (int, int, int)? _sortKey(String raw) {
    final sel = decodeSelectionAnchor(raw);
    if (sel != null) {
      return (sel.startPage, sel.startOffset, sel.endOffset);
    }
    final region = decodeRegionAnchor(raw);
    if (region != null) {
      final yOrder = (region.top * 10000).round();
      final xOrder = (region.left * 10000).round();
      return (region.pageNumber, yOrder, xOrder);
    }
    final dest = decodeDestHref(raw);
    if (dest != null) {
      final yOrder = ((dest.normalizedY ?? 0.0) * 10000).round();
      return (dest.pageNumber, yOrder, yOrder);
    }
    final page = decodePageCfi(raw);
    if (page != null) {
      return (page, 0, 0);
    }
    return null;
  }

  static Map<String, String> _parseQuery(String query) {
    final result = <String, String>{};
    for (final part in query.split('&')) {
      if (part.isEmpty) continue;
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      result[part.substring(0, eq)] = part.substring(eq + 1);
    }
    return result;
  }
}
