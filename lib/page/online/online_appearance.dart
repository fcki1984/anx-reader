import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/utils/load_default_font.dart' show defaultFontName;
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:chinese_font_library/chinese_font_library.dart';
import 'package:flutter/material.dart';

/// Read-only snapshot for an online library. The local application's theme,
/// font files and preferences are independent of this subtree.
class OnlineAppearance {
  const OnlineAppearance() : this._();

  const OnlineAppearance._({
    this.showStatistics = true,
    this.showAi = true,
    this.showNotes = true,
    this.reduceMotion = false,
    this.openBookAnimation = true,
    this.autoHideBottomBar = false,
    int? seed,
    Brightness? brightness,
    bool oled = false,
    bool ink = false,
    String? font,
  })  : _seed = seed,
        _brightness = brightness,
        _oled = oled,
        _ink = ink,
        _font = font;

  final bool showStatistics, showAi, showNotes;
  final bool reduceMotion, openBookAnimation, autoHideBottomBar;
  final int? _seed;
  final Brightness? _brightness;
  final bool _oled, _ink;
  final String? _font;

  static int? _color(Object? value) {
    if (value is int && value >= 0 && value <= 0xffffffff) {
      return value | 0xff000000;
    }
    if (value is String && RegExp(r'^#[a-fA-F0-9]{6}$').hasMatch(value)) {
      return 0xff000000 | int.parse(value.substring(1), radix: 16);
    }
    return ReaderPalette.values.where((p) => p.name == value).firstOrNull?.seed;
  }

  static Future<OnlineAppearance> load(CloudSyncClient client) async {
    final groups = await Future.wait([
      client.onlineJson('GET', '/api/preferences/values/appearance'),
      client.shelfPreferences(),
    ]);
    final appearance = groups.first['values'];
    if (appearance is! Map<String, dynamic>) {
      throw const FormatException('Missing appearance preferences');
    }
    final shelf = groups.last;
    // Old web settings remain the fallback for individual fields only.
    const display = [
      'themeColor',
      'themeMode',
      'eInkMode',
      'trueDarkMode',
      'reduceMotion'
    ];
    const navigation = [
      'bottomNavigatorShowStatistics',
      'bottomNavigatorShowAI',
      'bottomNavigatorShowNote'
    ];
    Map<String, dynamic> legacy = const {};
    if (display.any((key) => appearance[key] == null) ||
        navigation.any((key) => shelf[key] == null)) {
      final old =
          (await client.getPreferenceGroup('web_appearance'))['payload'];
      if (old is Map<String, dynamic>) legacy = old;
    }

    bool flag(Object? value, [bool fallback = false]) =>
        value is bool ? value : fallback;
    final ink = flag(appearance['eInkMode'] ?? legacy['eInk']);
    final font = await _interfaceFont(client, appearance['interfaceFont']);
    if (client.isCurrent?.call() == false) {
      throw StateError('Cloud library visit changed');
    }
    return OnlineAppearance._(
      seed: _color(appearance['themeColor'] ?? legacy['paletteId']),
      brightness: switch (appearance['themeMode'] ?? legacy['themeMode']) {
        'dark' => Brightness.dark,
        'light' => Brightness.light,
        _ => null,
      },
      oled: flag(appearance['trueDarkMode'] ?? legacy['trueDark']),
      ink: ink,
      font: font,
      reduceMotion:
          ink || flag(appearance['reduceMotion'] ?? legacy['reduceMotion']),
      showStatistics: flag(
          shelf['bottomNavigatorShowStatistics'] ?? legacy['showStatisticsTab'],
          true),
      showAi: flag(shelf['bottomNavigatorShowAI'] ?? legacy['showAiTab'], true),
      showNotes: flag(
          shelf['bottomNavigatorShowNote'] ?? legacy['showNotesTab'], true),
      autoHideBottomBar: flag(shelf['autoHideBottomBar']),
      openBookAnimation: flag(shelf['openBookAnimation'], true),
    );
  }

  Widget wrap(BuildContext context, Widget child) {
    final media = MediaQuery.of(context);
    final brightness = _brightness ?? media.platformBrightness;
    final scheme = _ink
        ? const ColorScheme.light(
            primary: Colors.black,
            onPrimary: Colors.white,
            primaryContainer: Color(0xffeeeeee),
            onPrimaryContainer: Colors.black,
            secondary: Colors.black,
            onSecondary: Colors.white,
            secondaryContainer: Color(0xffeeeeee),
            onSecondaryContainer: Colors.black,
            surface: Colors.white,
            surfaceContainer: Colors.white,
            surfaceContainerLow: Colors.white,
            surfaceContainerHigh: Color(0xffeeeeee),
            onSurface: Colors.black,
            onSurfaceVariant: Colors.black,
            outlineVariant: Colors.black,
            surfaceTint: Colors.transparent,
          )
        : ReaderPalette.scheme(
            Color(_seed ?? ReaderPalette.pine.seed), brightness,
            oled: _oled);
    final reduced = reduceMotion || media.disableAnimations;
    final base = ThemeData(
      colorScheme: scheme,
      fontFamily: _font,
      fontFamilyFallback: SystemChineseFont.fontFamilyFallback,
      scaffoldBackgroundColor: scheme.surface,
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      splashFactory: reduced ? NoSplash.splashFactory : null,
      highlightColor: reduced ? Colors.transparent : null,
    );
    final text = AnxUi.textTheme(base.textTheme, scheme);
    final theme = base.copyWith(
      primaryColor: scheme.primary,
      textTheme: text,
      appBarTheme: AppBarThemeData(
          backgroundColor: scheme.surface,
          foregroundColor: scheme.onSurface,
          scrolledUnderElevation: 0,
          titleTextStyle: text.headlineSmall),
      navigationBarTheme: NavigationBarThemeData(
          backgroundColor: scheme.surfaceContainer,
          indicatorColor: scheme.primaryContainer,
          labelTextStyle: WidgetStatePropertyAll(text.labelSmall)),
      navigationRailTheme: NavigationRailThemeData(
          backgroundColor: scheme.surface,
          indicatorColor: scheme.primaryContainer,
          selectedLabelTextStyle:
              text.labelSmall?.copyWith(color: scheme.primary),
          unselectedLabelTextStyle:
              text.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
    );
    return MediaQuery(
      data: media.copyWith(disableAnimations: reduced),
      child: Theme(data: theme, child: child),
    );
  }
}

// Flutter registers a family for the lifetime of the engine. Use a distinct
// alias for each client/version and retain neither font bytes nor file paths.
final _families = Expando<Map<String, Future<String?>>>();
int _nextFamily = 0;

Future<String?> _interfaceFont(CloudSyncClient client, Object? selected) async {
  if (selected is! String ||
      !RegExp(r'^anxFont_[a-f0-9]{12}$').hasMatch(selected) ||
      client.libraryId.isEmpty ||
      client.generation.isEmpty) {
    return null;
  }
  try {
    final items = await client.listAssets('font');
    final asset = items
        .where((a) => FontModel.cssFamilyForFileName(a.name) == selected)
        .firstOrNull;
    if (asset == null) {
      // As on Web, the bundled face is offered only if there is no cloud
      // override of its name. It is already part of the application bundle.
      return selected == FontModel.cssFamilyForFileName(defaultFontName)
          ? 'SourceHanSerif'
          : null;
    }
    if (asset.sizeBytes < 12 ||
        asset.sizeBytes > 32 << 20 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(asset.sha256)) {
      return null;
    }
    final cache = _families[client] ??= {};
    final version = asset.sha256;
    final loading = cache.putIfAbsent(version, () => _install(client, asset));
    String? family;
    try {
      return family = await loading;
    } finally {
      if (family == null && cache[version] == loading) cache.remove(version);
    }
  } on CloudAuthRevokedException {
    rethrow;
  } catch (_) {
    // A missing, changed or undecodable font must not alter the user's
    // selection. A subsequent refresh can retry the same version.
    return null;
  }
}

Future<String?> _install(CloudSyncClient client, CloudAssetInfo asset) async {
  final bytes =
      await client.onlineFont(asset.name, asset.sha256, asset.sizeBytes);
  if (bytes == null ||
      bytes.length != asset.sizeBytes ||
      client.isCurrent?.call() == false ||
      !_fontHeader(bytes)) {
    return null;
  }
  final family = 'AnxCloudUI${++_nextFamily}';
  await ui.loadFontFromList(bytes, fontFamily: family);
  return family;
}

bool _fontHeader(Uint8List bytes) {
  final header = ByteData.sublistView(bytes);
  final signature = header.getUint32(0);
  // WOFF and WOFF2 declare the decoded sfnt size at offset 16.
  if (signature == 0x774f4646 || signature == 0x774f4632) {
    if (bytes.length < 44) return false;
    final count = header.getUint16(12);
    final minSize = signature == 0x774f4646 ? 44 + 20 * count : 48;
    return count > 0 &&
        count <= 256 &&
        bytes.length >= minSize &&
        header.getUint32(8) == bytes.length &&
        header.getUint32(16) > 0 &&
        header.getUint32(16) <= 32 << 20;
  }
  if (signature != 0x00010000 && signature != 0x4f54544f) return false;
  final count = header.getUint16(4);
  if (count == 0 || count > 256 || 12 + count * 16 > bytes.length) return false;
  final required = {0x68656164, 0x636d6170, 0x6e616d65}; // head, cmap, name
  for (int i = 12; i < 12 + count * 16; i += 16) {
    final length = header.getUint32(i + 12);
    final offset = header.getUint32(i + 8);
    if (offset + length > bytes.length) return false;
    if (length > 0 && offset >= 12 + count * 16) {
      required.remove(header.getUint32(i));
    }
  }
  return required.isEmpty;
}
