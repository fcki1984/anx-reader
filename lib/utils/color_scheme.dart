import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:chinese_font_library/chinese_font_library.dart';
import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';

ThemeData colorSchema(
  Prefs prefsNotifier,
  BuildContext context,
  Brightness brightness,
) {
  if (prefsNotifier.eInkMode) brightness = Brightness.light;
  Color seedColor = prefsNotifier.themeColor;
  final isEinkMode = prefsNotifier.eInkMode;
  final colorScheme = isEinkMode
      ? const ColorScheme.light(
          primary: Colors.black,
          onPrimary: Colors.white,
          primaryContainer: Color(0xFFEEEEEE),
          onPrimaryContainer: Colors.black,
          secondary: Colors.grey,
          onSecondary: Colors.white,
          secondaryContainer: Color(0xFFEEEEEE),
          surfaceContainer: Colors.white,
          surfaceContainerLow: Colors.white,
          outlineVariant: Colors.black,
          onSurfaceVariant: Colors.black,
          onSecondaryContainer: Colors.black,
          surface: Colors.white,
          onSurface: Colors.black,
        )
      : ReaderPalette.scheme(seedColor, brightness,
          oled: prefsNotifier.trueDarkMode);

  ThemeData themeData = isEinkMode
      ? FlexThemeData.light(
          useMaterial3: true,
          swapLegacyOnMaterial3: true,
          colorScheme: colorScheme)
      : switch (brightness) {
          Brightness.light => FlexThemeData.light(
              useMaterial3: true,
              swapLegacyOnMaterial3: true,
              colorScheme: colorScheme,
            ),
          Brightness.dark => FlexThemeData.dark(
              useMaterial3: true,
              swapLegacyOnMaterial3: true,
              darkIsTrueBlack: prefsNotifier.trueDarkMode,
              colorScheme: colorScheme,
            )
        };

  return themeData
      .copyWith(
        colorScheme: colorScheme,
        primaryColor: colorScheme.primary,
        dividerColor: colorScheme.outlineVariant,
        appBarTheme: themeData.appBarTheme.copyWith(
          backgroundColor: colorScheme.surface,
          foregroundColor: colorScheme.onSurface,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
        ),
        navigationRailTheme: NavigationRailThemeData(
          indicatorColor: colorScheme.primaryContainer,
          selectedIconTheme:
              IconThemeData(color: colorScheme.onPrimaryContainer),
          selectedLabelTextStyle: TextStyle(
              color: colorScheme.primary, fontWeight: FontWeight.w600),
          unselectedIconTheme:
              IconThemeData(color: colorScheme.onSurfaceVariant),
          unselectedLabelTextStyle:
              TextStyle(color: colorScheme.onSurfaceVariant),
        ),
        sliderTheme: const SliderThemeData(year2023: false),
        progressIndicatorTheme:
            const ProgressIndicatorThemeData(year2023: false),
        scaffoldBackgroundColor: colorScheme.surface,
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: colorScheme.surface,
          modalBackgroundColor: colorScheme.surface,
          showDragHandle: null,
          dragHandleColor: colorScheme.outline,
          shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        ),
        drawerTheme:
            DrawerThemeData().copyWith(backgroundColor: colorScheme.surface),
        dialogTheme:
            DialogThemeData().copyWith(backgroundColor: colorScheme.surface),
        // #986: strip Material motion on e-ink to avoid ghosting / extra refreshes
        splashFactory: isEinkMode ? NoSplash.splashFactory : null,
        highlightColor: isEinkMode ? Colors.transparent : null,
        pageTransitionsTheme: isEinkMode
            ? PageTransitionsTheme(
                builders: {
                  for (final platform in TargetPlatform.values)
                    platform: const _NoAnimationPageTransitionsBuilder(),
                },
              )
            : themeData.pageTransitionsTheme,
      )
      .useSystemChineseFont(brightness);
}

class _NoAnimationPageTransitionsBuilder extends PageTransitionsBuilder {
  const _NoAnimationPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return child;
  }
}
