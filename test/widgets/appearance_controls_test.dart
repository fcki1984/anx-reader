import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/storege_info_model.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/onboarding_screen.dart';
import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:anx_reader/page/settings_page/storege.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/utils/color_scheme.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/utils/webView/gererate_url.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/context_menu/excerpt_menu.dart';
import 'package:anx_reader/widgets/icon_and_text.dart';
import 'package:anx_reader/widgets/settings/delete_font_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, ProviderScope;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FontStorage extends StorageInfo {
  _FontStorage(this.file);
  final File file;
  bool locked = false;

  @override
  Future<StorageInfoModel> build() async => StorageInfoModel(
        databaseSize: 0,
        books: const [],
        covers: const [],
        cacheSize: 0,
        clearableCacheSize: 0,
        logSize: 0,
        fonts: [
          (file: File('SourceHanSerifSC-Regular.otf'), bytes: 42),
          if (file.existsSync()) (file: file, bytes: file.lengthSync()),
        ],
      );

  @override
  Future<void> deleteFile(File selected) async {
    if (locked) throw const FileSystemException('locked');
    selected.deleteSync();
    state = AsyncData(await build());
  }
}

Future<L10n> mount(WidgetTester tester, Widget content,
    {Size size = const Size(320, 680),
    double scale = 1,
    Locale locale = const Locale('en'),
    Map<String, Object> initial = const {}}) async {
  SharedPreferences.setMockInitialValues(initial);
  await Prefs().initPrefs();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ChangeNotifierProvider.value(
    value: Prefs(),
    child: Builder(builder: (context) {
      final prefs = context.watch<Prefs>();
      return MaterialApp(
        navigatorKey: navigatorKey,
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        locale: locale,
        theme: colorSchema(prefs, context, Brightness.light),
        darkTheme: colorSchema(prefs, context, Brightness.dark),
        themeMode: prefs.themeMode,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: Scaffold(body: content),
      );
    }),
  ));
  await tester.pumpAndSettle();
  return L10n.of(navigatorKey.currentContext!);
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
      'a legacy script preference cannot authorize a new reader or import',
      (tester) async {
    await mount(tester, const SizedBox(), initial: {'enableJsForEpub': true});
    bool enabled({bool importing = false}) {
      final params =
          Uri.parse(generateUrl('book.epub', '', importing: importing))
              .queryParameters;
      return jsonDecode(params['style']!)['allowScript'] as bool;
    }

    expect(enabled(), isFalse);
    expect(Prefs().epubIsolatedExercises, isFalse);
    Prefs().epubIsolatedExercises = true;
    expect(Prefs().epubIsolatedExercises, isTrue);
    expect(enabled(), isFalse);
    expect(enabled(importing: true), isFalse);
    expect(
        (await Prefs().buildLibraryBackupPrefsMap())
            .containsKey('epubIsolatedExercises'),
        isFalse);
    Prefs().epubIsolatedExercises = false;
    await Prefs().applyPrefsBackupMap({
      'epubIsolatedExercises': {'type': 'bool', 'value': true},
    });
    expect(Prefs().epubIsolatedExercises, isFalse);
    await Prefs().applyLibraryBackupPrefsMap({
      'epubIsolatedExercises': {'type': 'bool', 'value': true},
    });
    expect(Prefs().epubIsolatedExercises, isFalse);
    expect((await Prefs().buildPrefsBackupMap()).containsKey('enableJsForEpub'),
        isFalse);
  });

  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh', 'CN'));
  });
  testWidgets(
      'wide onboarding shows the selected Pine preset and uses the real theme picker',
      (tester) async {
    final t = await mount(tester, OnboardingScreen(onComplete: () {}),
        size: const Size(1440, 900));
    await tap(tester, find.byIcon(Icons.arrow_forward));
    expect(find.byType(PalettePicker), findsOneWidget);
    expect(tester.getSize(find.byType(PalettePicker)).width,
        lessThanOrEqualTo(520));
    final pine = find.widgetWithText(ChoiceChip, t.uiPine);
    expect(tester.widget<ChoiceChip>(pine).selected, isTrue);
    await tap(tester, find.text(t.uiIndigo));
    expect(Prefs().themeColor, Color(ReaderPalette.indigo.seed));
    await tap(tester, find.text(t.settingsDarkMode));
    expect(Prefs().themeMode, ThemeMode.dark);
    await tap(tester, find.text(t.eInkMode));
    expect(find.byType(PalettePicker), findsNothing);
    expect(Prefs().openBookAnimation, isFalse);
    await tap(tester, find.text(t.eInkMode));
    expect(Prefs().themeMode, ThemeMode.dark);
    expect(Prefs().themeColor, Color(ReaderPalette.indigo.seed));
    expect(find.text(t.appearanceAnimationOff), findsOneWidget);
  });

  for (final locale in [
    const Locale('en'),
    const Locale('zh'),
    const Locale('zh', 'CN'),
    const Locale('zh', 'TW')
  ]) {
    testWidgets(
        'offline onboarding in a short window with large text ($locale)',
        (tester) async {
      var done = false;
      final t = await mount(
          tester, OnboardingScreen(onComplete: () => done = true),
          size: const Size(320, 480),
          scale: 1.8,
          locale: locale,
          initial: {'themeColor': Colors.purple.toARGB32()});
      await tap(tester, find.byIcon(Icons.arrow_forward));
      final custom = find.widgetWithText(ChoiceChip, t.uiCustom);
      expect(tester.widget<ChoiceChip>(custom).selected, isTrue);
      for (final tip in [t.onboardingSyncTip, t.onboardingAiTip]) {
        await tap(tester, find.byIcon(Icons.arrow_forward));
        expect(find.text('${t.onboardingSetUpLater}\n$tip'), findsOneWidget);
      }
      await tap(tester, find.byIcon(Icons.arrow_forward));
      await tap(tester, find.text(t.onboardingDone));
      expect(done, isTrue);
      expect(Prefs().themeColor.toARGB32(), Colors.purple.toARGB32());
      expect(Prefs().cloudSyncEnabled, isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('live light and dark previews save only on confirmation',
      (tester) async {
    const seed = Color(0xff3d335a);
    final t = await mount(tester, const PalettePicker(),
        initial: {'trueDarkMode': true}, scale: 1.4);
    for (final save in [false, true]) {
      await tap(tester, find.text(t.uiCustom));
      tester.widget<ColorPicker>(find.byType(ColorPicker)).onColorChanged(seed);
      await tester.pumpAndSettle();
      final labels = find.text(t.bookshelfTitle);
      final secondary = find.text(t.bookshelfAuthor);
      expect(labels, findsNWidgets(2));
      expect(secondary, findsNWidgets(2));
      for (final (i, brightness)
          in [Brightness.light, Brightness.dark].indexed) {
        final colors = ReaderPalette.scheme(seed, brightness, oled: true);
        expect(
            tester.widget<Text>(labels.at(i)).style!.color, colors.onSurface);
        expect(tester.widget<Text>(secondary.at(i)).style!.color,
            colors.onSurfaceVariant);
      }
      expect(Prefs().themeColor, Color(ReaderPalette.pine.seed));
      await tap(tester, find.text(save ? t.commonOk : t.commonCancel));
      expect(Prefs().themeColor, save ? seed : Color(ReaderPalette.pine.seed));
    }
  });

  testWidgets('restored layout, blank cover preview and navigation disclosure',
      (tester) async {
    final t = await mount(tester, const AppearanceSetting(),
        scale: 1.6, initial: {'bookshelfListView': true});
    await tap(tester, find.text(t.eInkMode));
    await tap(tester, find.text(t.eInkMode));
    expect(find.text(t.appearanceAnimationOff), findsOneWidget);
    final scroll = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(find.text(t.uiCovers), 240,
        scrollable: scroll);
    expect(Prefs().bookshelfListView, isTrue);
    await tap(tester, find.text(t.uiCovers));
    expect(Prefs().bookshelfListView, isFalse);
    await tap(tester, find.text(t.settingsBookshelfDefaultCoverShowTitle));
    expect(find.byType(GeneratedBookCover), findsNothing);
    await tap(tester, find.text(t.settingsBookshelfDefaultCoverShowAuthor));
    final preview = find.byType(GeneratedBookCover);
    expect(preview, findsOneWidget);
    expect(find.descendant(of: preview, matching: find.byType(Text)),
        findsNothing);
    expect(find.descendant(of: preview, matching: find.byIcon(Icons.book)),
        findsOneWidget);
    expect(find.text(t.appearanceCoverNoText), findsOneWidget);
    await tester.scrollUntilVisible(find.text(t.appearanceNavigationHint), 220,
        scrollable: scroll);
    for (final label in [t.navBarAI, t.navBarNotes, t.navBarStatistics]) {
      await tap(tester, find.text(label));
    }
    expect(Prefs().bottomNavigatorShowAI, isFalse);
    expect(Prefs().bottomNavigatorShowNote, isFalse);
    expect(Prefs().bottomNavigatorShowStatistics, isFalse);
  });

  testWidgets('icon-only parent actions and selection commands stay named',
      (tester) async {
    final t = await mount(
        tester,
        Column(children: [
          IconAndText(
              icon: const Icon(Icons.share), text: 'Send', onTap: () {}),
          PopupMenuButton<int>(
              itemBuilder: (_) => const [],
              child: const IconAndText(
                  icon: Icon(Icons.more_vert), text: 'Options')),
          ExcerptMenu(
              owner: null,
              expanded: false,
              onExpand: (_) {},
              annoCfi: '',
              annoContent: 'Text',
              onClose: () {},
              footnote: false,
              toggleTranslationMenu: (_) {},
              openCompanion: () {},
              selection: null,
              onRangeChanged: (_) {},
              toggleSearchMenu: ({show, query}) {}),
        ]),
        initial: {'showActionLabels': false});
    expect(find.bySemanticsLabel('Send'), findsOneWidget);
    expect(find.text('Options'), findsNothing);
    expect(find.bySemanticsLabel('Options'), findsOneWidget);
    expect(find.text(t.contextMenuCopy), findsNothing);
    expect(find.byTooltip(t.contextMenuCopy), findsOneWidget);
    expect(find.bySemanticsLabel(t.contextMenuCopy), findsOneWidget);
  });

  testWidgets(
      'restored appearance uses book fonts until the synced file is installed',
      (tester) async {
    final dir = Directory.systemTemp.createTempSync('anx-sync-font-');
    final original = documentPath;
    documentPath = dir.path;
    addTearDown(() {
      documentPath = original;
      dir.deleteSync(recursive: true);
    });
    final t = await mount(tester, const AppearanceSetting());
    const filename = '林间 #1.otf';
    final font = FontModel(label: 'old', name: 'customFont1', path: filename);
    await Prefs().applyPrefsBackupMap({
      'font': {'type': 'string', 'value': font.toJson()},
      'themeMode': {'type': 'string', 'value': 'dark'},
      'themeColor': {'type': 'int', 'value': Colors.purple.toARGB32()},
      'bookshelfListView': {'type': 'bool', 'value': true},
    });
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, t.uiCustom))
            .selected,
        isTrue);
    expect(Prefs().bookshelfListView, isTrue);
    expect(Prefs().themeMode, ThemeMode.dark);
    Map<String, dynamic> style() => jsonDecode(
        Uri.parse(generateUrl('book.epub', '')).queryParameters['style']!);
    expect(style()['fontName'], 'book');
    expect(style()['fontPath'], 'book');
    expect(Prefs().font.litePath, filename);
    final file = File('${getFontDir().path}/$filename')
      ..createSync(recursive: true);
    expect(style()['fontName'], FontModel.cssFamilyForFileName(filename));
    expect(Uri.parse(style()['fontPath']).pathSegments.last, filename);
    file.deleteSync();
    expect(style()['fontName'], 'book');
  });

  testWidgets(
      'deleting a shared reading font falls back only after disk success',
      (tester) async {
    final dir = Directory.systemTemp.createTempSync('anx-font-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/龙 #.otf')..writeAsStringSync('font fixture');
    final font =
        FontModel(label: 'old', name: 'customFont1', path: r'C:\Fonts\龙 #.otf');
    final storage = _FontStorage(file);
    final t = await mount(
        tester,
        ProviderScope(
            overrides: [storageInfoProvider.overrideWith(() => storage)],
            child: const StorageSettings()),
        initial: {
          'font': font.toJson(),
          'excerptShareFont': font.toJson(),
          'eInkMode': true
        });
    final fonts = find.widgetWithText(Tab, t.storageFontFile);
    await tester.scrollUntilVisible(fonts, 200,
        scrollable: find.byType(Scrollable).first);
    await tap(tester, fonts);
    expect(find.byType(DeleteFontButton), findsOneWidget);
    for (final action in ['back', 'cancel', 'error', 'delete']) {
      await tap(tester, find.byIcon(Icons.delete));
      expect(find.text(t.appearanceFontReadingFallback), findsOneWidget);
      expect(find.text(t.appearanceFontShareFallback), findsOneWidget);
      if (action == 'back') {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      } else {
        storage.locked = action == 'error';
        await tap(tester,
            find.text(action == 'cancel' ? t.commonCancel : t.commonDelete));
      }
      if (action == 'error') {
        expect(find.text(t.appearanceFontDeleteFailed), findsOneWidget);
        await tap(tester, find.text(t.commonOk));
      }
      if (action != 'delete') {
        expect(file.existsSync(), isTrue);
        expect(Prefs().font, font);
        expect(Prefs().excerptShareFont, font);
      }
    }
    expect(file.existsSync(), isFalse);
    expect(find.byType(DeleteFontButton), findsNothing);
    expect(Prefs().font.name, 'book');
    expect(Prefs().excerptShareFont.name, 'system');
  });

  for (final ink in [false, true]) {
    testWidgets(
        'navigation recovers on scroll, jump, shrink and tab switch, e-ink $ink',
        (tester) async {
      int count = 100;
      int tab = 0;
      late StateSetter update;
      late ScrollController controller;
      final t =
          await mount(tester, StatefulBuilder(builder: (context, setState) {
        update = setState;
        return MobileHomeFrame(
            autoHide: true,
            selected: tab,
            onSelect: (v) => setState(() => tab = v),
            destinations: const [
              NavigationDestination(icon: Icon(Icons.book), label: 'Books'),
              NavigationDestination(
                  icon: Icon(Icons.settings), label: 'Settings'),
            ],
            body: (c) {
              controller = c!;
              return ListView.builder(
                  controller: c,
                  itemExtent: 64,
                  itemCount: count,
                  itemBuilder: (_, i) => Text('Book $i'));
            });
      }), scale: 1.8, initial: {'eInkMode': ink});
      final bar = find.byType(NavigationBar);
      Future<void> scroll(double dy) async {
        await tester.drag(find.byType(ListView), Offset(0, dy));
        await tester.pumpAndSettle();
      }

      await scroll(-250);
      expect(bar, findsNothing);
      await scroll(90);
      expect(bar, findsOneWidget);
      await scroll(-250);
      await tap(tester, find.byTooltip(t.appearanceScrollToTop));
      expect(controller.offset, 0);
      expect(bar, findsOneWidget);
      await scroll(-250);
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(bar, findsOneWidget);
      await scroll(-250);
      update(() => count = 2);
      await tester.pumpAndSettle();
      expect(bar, findsOneWidget);
      await tap(tester, find.text('Settings'));
      expect(tab, 1);
      update(() => count = 100);
      await tester.pumpAndSettle();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(find.text('Book 99')).dy,
          lessThan(tester.getTopLeft(bar).dy));
    });
  }
}
