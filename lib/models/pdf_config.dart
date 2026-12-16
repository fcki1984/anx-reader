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

enum PdfColumnOrder { auto, original, leftFirst, rightFirst }

enum PdfReadingDirection {
  ltr,
  rtl;

  static PdfReadingDirection fromName(String? name) {
    for (final v in PdfReadingDirection.values) {
      if (v.name == name) return v;
    }
    return PdfReadingDirection.ltr;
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
    double? rightCropPercent,
    this.columnOrder = PdfColumnOrder.auto,
    this.reflowFontSize = 18.0,
    this.rotationQuarterTurns = 0,
    this.readingDirection = PdfReadingDirection.ltr,
    this.horizontalScrollLock = false,
    this.useOddEvenCrop = true,
  }) : rightCropPercent = rightCropPercent ?? manualCropPercent;

  final PdfViewMode viewMode;
  final PdfColorMode colorMode;
  final bool coverPageSeparate;
  final PdfMarginCropMode marginCropMode;

  /// Left trim. Older settings use the same value for both sides in `[0.0, 0.22]`.
  final double manualCropPercent;
  final double rightCropPercent;
  final PdfColumnOrder columnOrder;

  /// Text size in logical pixels for optional PDF reflow mode (`12.0..32.0`).
  final double reflowFontSize;

  /// Clockwise quarter turns (`0`, `1`, `2`, `3` -> 0° / 90° / 180° / 270°).
  final int rotationQuarterTurns;

  /// Reading direction used for facing-page spreads and horizontal arrow keys.
  final PdfReadingDirection readingDirection;

  /// Locks stray horizontal panning while reading in vertical scroll mode.
  final bool horizontalScrollLock;

  /// Enables separate odd/even content-bound detection for asymmetric margins.
  final bool useOddEvenCrop;

  static int normalizeQuarterTurns(int turns) => ((turns % 4) + 4) % 4;

  PdfConfig copyWith({
    PdfViewMode? viewMode,
    PdfColorMode? colorMode,
    bool? coverPageSeparate,
    PdfMarginCropMode? marginCropMode,
    double? manualCropPercent,
    double? rightCropPercent,
    PdfColumnOrder? columnOrder,
    double? reflowFontSize,
    int? rotationQuarterTurns,
    PdfReadingDirection? readingDirection,
    bool? horizontalScrollLock,
    bool? useOddEvenCrop,
  }) {
    return PdfConfig(
      viewMode: viewMode ?? this.viewMode,
      colorMode: colorMode ?? this.colorMode,
      coverPageSeparate: coverPageSeparate ?? this.coverPageSeparate,
      marginCropMode: marginCropMode ?? this.marginCropMode,
      manualCropPercent:
          (manualCropPercent ?? this.manualCropPercent).clamp(0.0, 0.22),
      rightCropPercent:
          (rightCropPercent ?? this.rightCropPercent).clamp(0.0, 0.22),
      columnOrder: columnOrder ?? this.columnOrder,
      reflowFontSize: (reflowFontSize ?? this.reflowFontSize).clamp(12.0, 32.0),
      rotationQuarterTurns: normalizeQuarterTurns(
        rotationQuarterTurns ?? this.rotationQuarterTurns,
      ),
      readingDirection: readingDirection ?? this.readingDirection,
      horizontalScrollLock: horizontalScrollLock ?? this.horizontalScrollLock,
      useOddEvenCrop: useOddEvenCrop ?? this.useOddEvenCrop,
    );
  }

  Map<String, dynamic> toJson() => {
        'viewMode': viewMode.name,
        'colorMode': colorMode.name,
        'coverPageSeparate': coverPageSeparate,
        'marginCropMode': marginCropMode.name,
        'manualCropPercent': manualCropPercent,
        'rightCropPercent': rightCropPercent,
        'columnOrder': columnOrder.name,
        'reflowFontSize': reflowFontSize,
        'rotationQuarterTurns': normalizeQuarterTurns(rotationQuarterTurns),
        'readingDirection': readingDirection.name,
        'horizontalScrollLock': horizontalScrollLock,
        'useOddEvenCrop': useOddEvenCrop,
      };

  String toJsonString() => jsonEncode(toJson());

  factory PdfConfig.fromJson(Map<String, dynamic> json) {
    final rawCrop = (json['manualCropPercent'] as num?)?.toDouble() ?? 0.08;
    final rawReflow = (json['reflowFontSize'] as num?)?.toDouble() ?? 18.0;
    final rawRotation = (json['rotationQuarterTurns'] as num?)?.toInt() ?? 0;
    return PdfConfig(
      viewMode: PdfViewMode.fromName(json['viewMode'] as String?),
      colorMode: PdfColorMode.fromName(json['colorMode'] as String?),
      coverPageSeparate: json['coverPageSeparate'] as bool? ?? true,
      marginCropMode:
          PdfMarginCropMode.fromName(json['marginCropMode'] as String?),
      manualCropPercent: rawCrop.clamp(0.0, 0.22),
      rightCropPercent:
          ((json['rightCropPercent'] as num?)?.toDouble() ?? rawCrop)
              .clamp(0.0, 0.22),
      columnOrder: PdfColumnOrder.values.firstWhere(
          (order) => order.name == json['columnOrder'],
          orElse: () => PdfColumnOrder.auto),
      reflowFontSize: rawReflow.clamp(12.0, 32.0),
      rotationQuarterTurns: normalizeQuarterTurns(rawRotation),
      readingDirection:
          PdfReadingDirection.fromName(json['readingDirection'] as String?),
      horizontalScrollLock: json['horizontalScrollLock'] as bool? ?? false,
      useOddEvenCrop: json['useOddEvenCrop'] as bool? ?? true,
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
