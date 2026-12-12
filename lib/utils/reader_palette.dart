import 'package:flutter/material.dart';

/// Presets use the same persistent ARGB seed as the existing custom picker.
enum ReaderPalette {
  pine(
      0xFF146550,
      0xFF98D9BF,
      0xFF0B3529,
      0xFFFAF9F5,
      0xFFFFFEFA,
      0xFF202C28,
      0xFF606B65,
      0xFFE2EEE5,
      0xFFDEDFD7,
      0xFF151C1A,
      0xFF202A27,
      0xFFE5EBE6,
      0xFFB3BFB9,
      0xFF253D34,
      0xFF39443F),
  indigo(
      0xFF4055A1,
      0xFFB7C5FF,
      0xFF142755,
      0xFFF6F7FC,
      0xFFFFFFFF,
      0xFF21283C,
      0xFF5C647B,
      0xFFE6EAFB,
      0xFFDCE0ED,
      0xFF151923,
      0xFF222736,
      0xFFE8EBFA,
      0xFFB3BCD5,
      0xFF293553,
      0xFF3B4156),
  clay(
      0xFF934330,
      0xFFFFB6A4,
      0xFF4B2115,
      0xFFFBF7F3,
      0xFFFFFDFA,
      0xFF382923,
      0xFF715F55,
      0xFFF5E6DB,
      0xFFE1D8CE,
      0xFF211917,
      0xFF2C2420,
      0xFFF4E7E0,
      0xFFCEB8AE,
      0xFF493027,
      0xFF58443D);

  const ReaderPalette(
      this.seed,
      this.nightPrimary,
      this.nightOnPrimary,
      this.background,
      this.panel,
      this.ink,
      this.muted,
      this.tint,
      this.line,
      this.nightBackground,
      this.nightPanel,
      this.nightInk,
      this.nightMuted,
      this.nightTint,
      this.nightLine);

  final int seed, nightPrimary, nightOnPrimary;
  final int background, panel, ink, muted, tint, line;
  final int nightBackground,
      nightPanel,
      nightInk,
      nightMuted,
      nightTint,
      nightLine;

  static ColorScheme scheme(Color color, Brightness brightness,
      {required bool oled}) {
    final dark = brightness == Brightness.dark;
    final palette = values.where((p) => p.seed == color.toARGB32()).firstOrNull;
    final generated = ColorScheme.fromSeed(
      seedColor: color,
      brightness: brightness,
      surface: dark
          ? (oled ? Colors.black : const Color(0xFF1C1C1E))
          : const Color(0xFFF2F2F7),
      surfaceContainer: dark ? const Color(0xFF2C2C2E) : Colors.white,
    );
    if (palette == null) return generated;

    final primary = Color(dark ? palette.nightPrimary : palette.seed);
    final text = Color(dark ? palette.nightInk : palette.ink);
    final wash = Color(dark ? palette.nightTint : palette.tint);
    final surface = dark && oled
        ? Colors.black
        : Color(dark ? palette.nightBackground : palette.background);
    final panel = dark && oled
        ? const Color(0xFF111111)
        : Color(dark ? palette.nightPanel : palette.panel);
    return generated.copyWith(
      primary: primary,
      onPrimary: dark ? Color(palette.nightOnPrimary) : Colors.white,
      primaryContainer: wash,
      onPrimaryContainer: primary,
      secondaryContainer: wash,
      onSecondaryContainer: primary,
      surface: surface,
      surfaceContainer: panel,
      surfaceContainerLow: panel,
      surfaceContainerLowest: dark ? surface : panel,
      onSurface: text,
      onSurfaceVariant: Color(dark ? palette.nightMuted : palette.muted),
      outlineVariant: Color(dark ? palette.nightLine : palette.line),
      surfaceTint: primary,
    );
  }
}
