import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:flutter/material.dart';

/// Color filter matrices applied exclusively to PDF page images via
/// `PdfViewerParams.pageImageColorFilter`, keeping selections, links,
/// search hits, and annotation overlays unfiltered and crisp.
class PdfColorFilters {
  const PdfColorFilters._();

  static ColorFilter? buildPageImageColorFilter({
    required PdfColorMode mode,
    ReadTheme? readTheme,
  }) {
    switch (mode) {
      case PdfColorMode.original:
        return null;
      case PdfColorMode.darkInvert:
        // Soft dark-mode inversion: white (#FFFFFF) -> #1E1E1E, black (#000000) -> #DCDCDC.
        // Avoids harsh pure-black/pure-white contrast on OLED & desktop monitors.
        const double scale = -(220.0 - 30.0) / 255.0; // -0.7451
        const double offset = 220.0;
        return const ColorFilter.matrix(<double>[
          scale, 0, 0, 0, offset,
          0, scale, 0, 0, offset,
          0, 0, scale, 0, offset,
          0, 0, 0, 1, 0,
        ]);
      case PdfColorMode.sepia:
        // Warm eye-care tint resembling natural cream paper.
        return const ColorFilter.matrix(<double>[
          0.95, 0.03, 0.0, 0, 4,
          0.02, 0.91, 0.0, 0, 0,
          0.0, 0.02, 0.80, 0, 0,
          0, 0, 0, 1, 0,
        ]);
      case PdfColorMode.followTheme:
        if (readTheme == null) return null;
        final bg = _parseThemeColor(readTheme.backgroundColor, Colors.white);
        final fg = _parseThemeColor(readTheme.textColor, Colors.black);
        // Map black (0) -> fg, white (1) -> bg along Rec.709 luminance.
        final bgR = (bg.r * 255.0);
        final bgG = (bg.g * 255.0);
        final bgB = (bg.b * 255.0);
        final fgR = (fg.r * 255.0);
        final fgG = (fg.g * 255.0);
        final fgB = (fg.b * 255.0);

        final dR = (bgR - fgR) / 255.0;
        final dG = (bgG - fgG) / 255.0;
        final dB = (bgB - fgB) / 255.0;

        const lR = 0.2126;
        const lG = 0.7152;
        const lB = 0.0722;

        return ColorFilter.matrix(<double>[
          dR * lR, dR * lG, dR * lB, 0, fgR,
          dG * lR, dG * lG, dG * lB, 0, fgG,
          dB * lR, dB * lG, dB * lB, 0, fgB,
          0, 0, 0, 1, 0,
        ]);
    }
  }

  static Color viewerBackgroundColor({
    required PdfColorMode mode,
    required ThemeData theme,
    ReadTheme? readTheme,
  }) {
    switch (mode) {
      case PdfColorMode.original:
        return theme.brightness == Brightness.dark
            ? const Color(0xFF202124)
            : const Color(0xFFE8EAED);
      case PdfColorMode.darkInvert:
        return const Color(0xFF121212);
      case PdfColorMode.sepia:
        return const Color(0xFFE6DEC8);
      case PdfColorMode.followTheme:
        if (readTheme != null) {
          final bg = _parseThemeColor(readTheme.backgroundColor, theme.scaffoldBackgroundColor);
          return Color.lerp(bg, Colors.black, 0.08) ?? bg;
        }
        return theme.scaffoldBackgroundColor;
    }
  }

  static Color _parseThemeColor(String hex, Color fallback) {
    final cleaned = hex.trim().replaceFirst('#', '');
    final parsed = int.tryParse(cleaned, radix: 16);
    if (parsed == null) return fallback;
    if (cleaned.length == 6) {
      return Color(0xFF000000 | parsed);
    }
    return Color(parsed);
  }
}
