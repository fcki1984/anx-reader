import 'dart:convert';
import 'package:flutter/material.dart';

enum PdfViewMode {
  verticalScroll,
  horizontalScroll,
  facingPages;

  static PdfViewMode fromName(String? name) {
    for (final v in PdfViewMode.values) {
      if (v.name == name) return v;
    }
    return PdfViewMode.verticalScroll;
  }
}

enum PdfColorMode {
  original,
  darkInvert,
  sepia,
  followTheme;

  static PdfColorMode fromName(String? name) {
    for (final v in PdfColorMode.values) {
      if (v.name == name) return v;
    }
    return PdfColorMode.original;
  }
}

enum PdfMarginCropMode {
  off,
  auto,
  manual;

  static PdfMarginCropMode fromName(String? name) {
    for (final v in PdfMarginCropMode.values) {
      if (v.name == name) return v;
    }
    return PdfMarginCropMode.off;
  }
}

@immutable
class PdfConfig {
  const PdfConfig({
    this.viewMode = PdfViewMode.verticalScroll,
    this.colorMode = PdfColorMode.original,
    this.coverPageSeparate = true,
    this.marginCropMode = PdfMarginCropMode.off,
    this.manualCropPercent = 0.08,
    this.reflowFontSize = 18.0,
  });

  final PdfViewMode viewMode;
  final PdfColorMode colorMode;
  final bool coverPageSeparate;
  final PdfMarginCropMode marginCropMode;

  /// Manual horizontal margin trim ratio per side in `[0.0, 0.22]`.
  final double manualCropPercent;

  /// Text size in logical pixels for optional PDF reflow mode (`12.0..32.0`).
  final double reflowFontSize;

  PdfConfig copyWith({
    PdfViewMode? viewMode,
    PdfColorMode? colorMode,
    bool? coverPageSeparate,
    PdfMarginCropMode? marginCropMode,
    double? manualCropPercent,
    double? reflowFontSize,
  }) {
    return PdfConfig(
      viewMode: viewMode ?? this.viewMode,
      colorMode: colorMode ?? this.colorMode,
      coverPageSeparate: coverPageSeparate ?? this.coverPageSeparate,
      marginCropMode: marginCropMode ?? this.marginCropMode,
      manualCropPercent:
          (manualCropPercent ?? this.manualCropPercent).clamp(0.0, 0.22),
      reflowFontSize: (reflowFontSize ?? this.reflowFontSize).clamp(12.0, 32.0),
    );
  }

  Map<String, dynamic> toJson() => {
        'viewMode': viewMode.name,
        'colorMode': colorMode.name,
        'coverPageSeparate': coverPageSeparate,
        'marginCropMode': marginCropMode.name,
        'manualCropPercent': manualCropPercent,
        'reflowFontSize': reflowFontSize,
      };

  String toJsonString() => jsonEncode(toJson());

  factory PdfConfig.fromJson(Map<String, dynamic> json) {
    final rawCrop = (json['manualCropPercent'] as num?)?.toDouble() ?? 0.08;
    final rawReflow = (json['reflowFontSize'] as num?)?.toDouble() ?? 18.0;
    return PdfConfig(
      viewMode: PdfViewMode.fromName(json['viewMode'] as String?),
      colorMode: PdfColorMode.fromName(json['colorMode'] as String?),
      coverPageSeparate: json['coverPageSeparate'] as bool? ?? true,
      marginCropMode:
          PdfMarginCropMode.fromName(json['marginCropMode'] as String?),
      manualCropPercent: rawCrop.clamp(0.0, 0.22),
      reflowFontSize: rawReflow.clamp(12.0, 32.0),
    );
  }

  factory PdfConfig.fromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return const PdfConfig();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return PdfConfig.fromJson(decoded);
      }
      if (decoded is Map) {
        return PdfConfig.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const PdfConfig();
  }
}
