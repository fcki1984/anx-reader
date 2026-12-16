import 'package:flutter/material.dart';

/// App chrome only. Book fonts, page colors and user-selected text scale are
/// independent of these styles.
abstract final class AnxUi {
  static const navigationIcon = 24.0;
  static const toolbarIcon = 22.0;
  static const auxiliaryIcon = 18.0;
  static const tapSize = Size.square(kMinInteractiveDimension);
  static const panelRadius = 18.0;
  static const readingText = 17.0;

  static TextTheme textTheme(TextTheme base, ColorScheme colors) {
    TextStyle style(TextStyle? original, double size,
            {FontWeight weight = FontWeight.w400,
            double height = 1.4,
            Color? color}) =>
        (original ?? const TextStyle()).copyWith(
          color: color ?? colors.onSurface,
          fontSize: size,
          fontWeight: weight,
          height: height,
          letterSpacing: 0,
        );

    return base.copyWith(
      headlineSmall:
          style(base.headlineSmall, 24, weight: FontWeight.w600, height: 1.25),
      titleLarge: style(base.titleLarge, 20, weight: FontWeight.w600),
      titleMedium: style(base.titleMedium, 18, weight: FontWeight.w600),
      titleSmall: style(base.titleSmall, 16, weight: FontWeight.w600),
      bodyLarge: style(base.bodyLarge, 16),
      bodyMedium: style(base.bodyMedium, 14),
      bodySmall: style(base.bodySmall, 14, color: colors.onSurfaceVariant),
      labelLarge: style(base.labelLarge, 14, weight: FontWeight.w500),
      labelMedium: style(base.labelMedium, 14, weight: FontWeight.w500),
      labelSmall: style(base.labelSmall, 12, weight: FontWeight.w500),
    );
  }
}
