import 'package:anx_reader/l10n/generated/L10n.dart';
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
      0xFF58443D),
  violet(
      0xFF6D488E,
      0xFFDABBF4,
      0xFF34154D,
      0xFFF9F6FB,
      0xFFFFFDFF,
      0xFF302636,
      0xFF695E72,
      0xFFEEE5F6,
      0xFFE2DBE6,
      0xFF1D1923,
      0xFF272230,
      0xFFF1E7F7,
      0xFFCABAD4,
      0xFF453052,
      0xFF514257),
  sea(
      0xFF126676,
      0xFF90D9E5,
      0xFF003842,
      0xFFF3F9F9,
      0xFFFCFFFF,
      0xFF182F33,
      0xFF52676B,
      0xFFD8EEF1,
      0xFFD4E3E4,
      0xFF122022,
      0xFF1C2A2D,
      0xFFE0F0F1,
      0xFFAEC7CB,
      0xFF1E4249,
      0xFF354D53),
  amber(
      0xFF81570E,
      0xFFECC37F,
      0xFF422B00,
      0xFFFBF7ED,
      0xFFFFFDF7,
      0xFF352C1D,
      0xFF6E624F,
      0xFFF5E8CA,
      0xFFE6DFCD,
      0xFF211D15,
      0xFF2D271C,
      0xFFF4EBD5,
      0xFFCEC0A6,
      0xFF493816,
      0xFF594D36);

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

  String label(L10n l) => switch (this) {
        pine => l.uiPine,
        indigo => l.uiIndigo,
        clay => l.uiClay,
        violet => l.uiViolet,
        sea => l.uiSea,
        amber => l.uiAmber,
      };

  static ReaderPalette? fromSeed(Color color) =>
      values.where((p) => p.seed == color.toARGB32()).firstOrNull;

  static ColorScheme scheme(Color color, Brightness brightness,
      {required bool oled}) {
    final dark = brightness == Brightness.dark;
    final palette = fromSeed(color);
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
