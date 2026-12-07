import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:pdfrx/pdfrx.dart';

class PdfCropTransform {
  const PdfCropTransform({
    required this.zoomFactor,
    required this.centerXRatio,
  });

  /// Multiplier relative to the viewer's fit-width home zoom (`>= 1.0`).
  final double zoomFactor;

  /// Normalized horizontal center of the content in `[0.0, 1.0]`.
  final double centerXRatio;
}

/// Caches auto-crop content bounds per page AND tracks stable odd/even page
/// unions for scanned books with asymmetric left/right binding gutters.
class PdfOddEvenCropCache {
  PdfOddEvenCropCache({this.maxPerPageEntries = 64});

  final int maxPerPageEntries;
  final Map<int, Rect> _perPage = {};
  Rect? _oddUnion;
  Rect? _evenUnion;

  Rect? boundsForPage(int pageNumber, {required bool useOddEven}) {
    final exact = _perPage[pageNumber];
    if (!useOddEven) return exact;
    final parityBounds = pageNumber.isOdd ? _oddUnion : _evenUnion;
    if (exact != null && parityBounds != null) {
      return PdfMarginCropper.unionBounds(exact, parityBounds);
    }
    return exact ?? parityBounds;
  }

  void recordPageBounds(int pageNumber, Rect bounds) {
    if (_perPage.length >= maxPerPageEntries) {
      _perPage.remove(_perPage.keys.first);
    }
    _perPage[pageNumber] = bounds;

    // Ignore near-full-page fallback rects when refining odd/even unions so a
    // blank cover or full-bleed illustration does not erase real gutter crops.
    final isMeaningfulCrop = (bounds.right - bounds.left) < 0.96;
    if (!isMeaningfulCrop) return;

    if (pageNumber.isOdd) {
      _oddUnion = _oddUnion == null
          ? bounds
          : PdfMarginCropper.unionBounds(_oddUnion!, bounds);
    } else {
      _evenUnion = _evenUnion == null
          ? bounds
          : PdfMarginCropper.unionBounds(_evenUnion!, bounds);
    }
  }

  void clear() {
    _perPage.clear();
    _oddUnion = null;
    _evenUnion = null;
  }
}

/// KOReader-inspired automatic and manual PDF white-margin cropping utilities.
///
/// Auto-crop renders a tiny probe thumbnail (240px wide, <10ms on PDFium),
/// locates the non-white ink bounding box with single-pixel noise immunity,
/// supports asymmetric odd/even binding gutters via [PdfOddEvenCropCache],
/// and derives a zoom multiplier + horizontal center ratio that keeps all
/// `pdfrx` text-selection, annotation, and link coordinates 1:1 intact.
class PdfMarginCropper {
  const PdfMarginCropper._();

  static const int _probeWidth = 240;
  static const int _probeMaxHeight = 480;

  /// Returns the minimal bounding rect covering both [a] and [b], clamped to
  /// normalized `[0.0, 1.0]` coordinates.
  static Rect unionBounds(Rect a, Rect b) {
    return Rect.fromLTRB(
      math.min(a.left, b.left).clamp(0.0, 1.0),
      math.min(a.top, b.top).clamp(0.0, 1.0),
      math.max(a.right, b.right).clamp(0.0, 1.0),
      math.max(a.bottom, b.bottom).clamp(0.0, 1.0),
    );
  }

  /// Renders a lightweight probe bitmap of [page] and returns the normalized
  /// ink bounding rectangle in `[0.0, 1.0] x [0.0, 1.0]`.
  static Future<Rect> probePageContentBounds(PdfPage page) async {
    final safeW = page.width > 0 ? page.width : 595.0;
    final safeH = page.height > 0 ? page.height : 842.0;
    final targetW = _probeWidth;
    final targetH =
        (targetW * safeH / safeW).round().clamp(16, _probeMaxHeight);

    final rendered = await page.render(
      width: targetW,
      height: targetH,
      fullWidth: targetW.toDouble(),
      fullHeight: targetH.toDouble(),
      backgroundColor: 0xFFFFFFFF,
    );
    if (rendered == null) {
      return const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
    }
    try {
      return detectContentBoundsFromBgra(
        rendered.pixels,
        rendered.width,
        rendered.height,
      );
    } finally {
      rendered.dispose();
    }
  }

  /// Detects the normalized content bounding box from a BGRA8888 pixel buffer.
  ///
  /// - Pixels whose luminance `< [whiteThreshold]` count as "ink".
  /// - Uses a per-row / per-column ink threshold (`minInkPixels`) so stray
  ///   single-pixel scan dust does not defeat margin detection.
  /// - Clamps resulting width/height to `[0.45, 1.0]` so blank or sparse
  ///   chapter-opener pages never over-zoom into unreadable strips.
  static Rect detectContentBoundsFromBgra(
    Uint8List bgraPixels,
    int width,
    int height, {
    int whiteThreshold = 240,
    double paddingRatio = 0.018,
  }) {
    if (width <= 0 || height <= 0 || bgraPixels.length < width * height * 4) {
      return const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
    }

    final colInk = Int32List(width);
    final rowInk = Int32List(height);

    for (int y = 0; y < height; y++) {
      final rowBase = y * width * 4;
      for (int x = 0; x < width; x++) {
        final idx = rowBase + x * 4;
        final b = bgraPixels[idx];
        final g = bgraPixels[idx + 1];
        final r = bgraPixels[idx + 2];
        // Fast integer approximation of Rec.601 luminance
        final lum = (r * 77 + g * 150 + b * 29) >> 8;
        if (lum < whiteThreshold) {
          colInk[x]++;
          rowInk[y]++;
        }
      }
    }

    final minColInk = math.max(2, (height * 0.008).round());
    final minRowInk = math.max(2, (width * 0.008).round());

    int left = 0;
    while (left < width && colInk[left] < minColInk) {
      left++;
    }
    int right = width - 1;
    while (right > left && colInk[right] < minColInk) {
      right--;
    }

    int top = 0;
    while (top < height && rowInk[top] < minRowInk) {
      top++;
    }
    int bottom = height - 1;
    while (bottom > top && rowInk[bottom] < minRowInk) {
      bottom--;
    }

    // Blank or nearly blank page -> return full page safely.
    if (left >= right || top >= bottom) {
      return const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
    }

    var normLeft = (left / width - paddingRatio).clamp(0.0, 0.45);
    var normRight = ((right + 1) / width + paddingRatio).clamp(0.55, 1.0);
    var normTop = (top / height - paddingRatio).clamp(0.0, 0.45);
    var normBottom = ((bottom + 1) / height + paddingRatio).clamp(0.55, 1.0);

    // Ensure safe minimum content span of 0.45 in both axes.
    if (normRight - normLeft < 0.45) {
      final cx = (normLeft + normRight) / 2;
      normLeft = (cx - 0.225).clamp(0.0, 0.55);
      normRight = (normLeft + 0.45).clamp(0.45, 1.0);
    }
    if (normBottom - normTop < 0.45) {
      final cy = (normTop + normBottom) / 2;
      normTop = (cy - 0.225).clamp(0.0, 0.55);
      normBottom = (normTop + 0.45).clamp(0.45, 1.0);
    }

    return Rect.fromLTRB(normLeft, normTop, normRight, normBottom);
  }

  /// Converts a normalized content bounding rect into a zoom multiplier
  /// relative to the viewer's fit-width baseline and a normalized horizontal
  /// center ratio.
  static PdfCropTransform computeAutoCropTransform(Rect contentBounds) {
    final spanX = (contentBounds.right - contentBounds.left).clamp(0.45, 1.0);
    final zoomFactor = (1.0 / spanX).clamp(1.0, 2.2);
    final centerX = contentBounds.center.dx.clamp(0.25, 0.75);
    return PdfCropTransform(
      zoomFactor: zoomFactor,
      centerXRatio: centerX,
    );
  }

  /// Computes a symmetric manual crop transform for trimming [marginPercent]
  /// (e.g. `0.10` trims 10% on left + 10% on right -> `1.25x` zoom).
  static PdfCropTransform computeManualCropTransform(double marginPercent) {
    final safeMargin = marginPercent.clamp(0.0, 0.22);
    final spanX = (1.0 - safeMargin * 2).clamp(0.56, 1.0);
    return PdfCropTransform(
      zoomFactor: (1.0 / spanX).clamp(1.0, 1.85),
      centerXRatio: 0.5,
    );
  }
}
