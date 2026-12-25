import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:chinese_font_library/chinese_font_library.dart';
import 'package:flex_color_scheme/flex_color_scheme.dart';
import 'package:flutter/material.dart';

ThemeData colorSchema(
  Prefs prefsNotifier,
  BuildContext context,
  Brightness brightness, {bool reducedMotion = false}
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

  final text = AnxUi.textTheme(
      themeData.textTheme.useSystemChineseFont(brightness), colorScheme);
  const controlStyle = ButtonStyle(
    iconSize: WidgetStatePropertyAll(AnxUi.auxiliaryIcon),
    minimumSize: WidgetStatePropertyAll(AnxUi.tapSize),
    visualDensity: VisualDensity.standard,
  );
  const toolbar = IconThemeData(size: AnxUi.toolbarIcon);
  return themeData.copyWith(
    colorScheme: colorScheme,
    primaryColor: colorScheme.primary,
    textTheme: text,
    visualDensity: VisualDensity.standard,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    iconTheme: themeData.iconTheme
        .copyWith(color: colorScheme.onSurfaceVariant, size: AnxUi.toolbarIcon),
    iconButtonTheme: const IconButtonThemeData(
      style: ButtonStyle(
        iconSize: WidgetStatePropertyAll(AnxUi.toolbarIcon),
        minimumSize: WidgetStatePropertyAll(AnxUi.tapSize),
        visualDensity: VisualDensity.standard,
      ),
    ),
    filledButtonTheme: const FilledButtonThemeData(style: controlStyle),
    outlinedButtonTheme: const OutlinedButtonThemeData(style: controlStyle),
    textButtonTheme: const TextButtonThemeData(style: controlStyle),
    listTileTheme: themeData.listTileTheme.copyWith(
      titleTextStyle: text.bodyLarge,
      subtitleTextStyle: text.bodySmall,
      iconColor: colorScheme.onSurfaceVariant,
      selectedColor: colorScheme.primary,
      minTileHeight: kMinInteractiveDimension,
      minLeadingWidth: AnxUi.toolbarIcon,
      horizontalTitleGap: 12,
    ),
    popupMenuTheme: themeData.popupMenuTheme.copyWith(
      color: colorScheme.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      textStyle: text.bodyLarge,
      labelTextStyle: WidgetStatePropertyAll(text.bodyLarge),
      iconSize: AnxUi.toolbarIcon,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AnxUi.panelRadius),
        side: BorderSide(color: colorScheme.outlineVariant),
      ),
    ),
    cardTheme: themeData.cardTheme.copyWith(
      color: colorScheme.surfaceContainer,
      elevation: 0,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AnxUi.panelRadius)),
    ),
    snackBarTheme: themeData.snackBarTheme.copyWith(
      backgroundColor: colorScheme.inverseSurface,
      contentTextStyle:
          text.bodyMedium?.copyWith(color: colorScheme.onInverseSurface),
      actionTextColor: colorScheme.inversePrimary,
    ),
    dividerColor: colorScheme.outlineVariant,
    appBarTheme: themeData.appBarTheme.copyWith(
      backgroundColor: colorScheme.surface,
      foregroundColor: colorScheme.onSurface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleTextStyle: text.headlineSmall,
      iconTheme: toolbar.copyWith(color: colorScheme.onSurface),
      actionsIconTheme: toolbar.copyWith(color: colorScheme.onSurface),
    ),
    navigationRailTheme: NavigationRailThemeData(
      indicatorColor: colorScheme.primaryContainer,
      selectedIconTheme: IconThemeData(
          color: colorScheme.onPrimaryContainer, size: AnxUi.navigationIcon),
      selectedLabelTextStyle: text.labelSmall
          ?.copyWith(color: colorScheme.primary, fontWeight: FontWeight.w600),
      unselectedIconTheme: IconThemeData(
          color: colorScheme.onSurfaceVariant, size: AnxUi.navigationIcon),
      unselectedLabelTextStyle:
          text.labelSmall?.copyWith(color: colorScheme.onSurfaceVariant),
    ),
    sliderTheme: const SliderThemeData(year2023: false),
    progressIndicatorTheme: const ProgressIndicatorThemeData(year2023: false),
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
    dialogTheme: themeData.dialogTheme.copyWith(
      backgroundColor: colorScheme.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: text.titleLarge,
      contentTextStyle: text.bodyLarge,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AnxUi.panelRadius)),
    ),
    // #986: strip Material motion on e-ink to avoid ghosting / extra refreshes
    splashFactory: isEinkMode ? NoSplash.splashFactory : null,
    highlightColor: isEinkMode ? Colors.transparent : null,
    pageTransitionsTheme: isEinkMode || reducedMotion
        ? PageTransitionsTheme(
            builders: {
              for (final platform in TargetPlatform.values)
                platform: const _NoAnimationPageTransitionsBuilder(),
            },
          )
        : themeData.pageTransitionsTheme,
  );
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
