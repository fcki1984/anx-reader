import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/writing_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show AppAppearance, navigatorKey;
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/utils/font_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/reading_page/book_style_sliders.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/style_settings.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as provider;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final defaults = BookStyle();
  final custom = BookStyle(
    fontSize: 1.9,
    lineHeight: 2.4,
    paragraphSpacing: 4.5,
    sideMargin: 8,
    topMargin: 120,
    bottomMargin: 20,
    headingFontSize: 1.3,
    fontWeight: 700,
    letterSpacing: 2,
    indent: -0.5,
    fontFamily: 'Test font',
    wordSpacing: 3,
    maxColumnCount: 2,
    columnThreshold: 900,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'readStyle': custom.toJson(),
      'customCSS': 'p { color: red; }',
      'showActionLabels': true,
    });
    await Prefs().initPrefs();
  });

  Future<void> mount(WidgetTester tester, Widget content) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(body: content),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Widget quickPanel() => IntrinsicHeight(
        child: StyleWidget(
          themes: const [],
          epubPlayerKey: GlobalKey(),
          setCurrentPage: (_) {},
          hideAppBarAndBottomBar: (_) {},
        ),
      );

  const dialog = Dialog(child: SingleChildScrollView(child: StyleSettings()));

  test('the complete paragraph spacing slider range round-trips', () {
    for (var step = 0; step <= 10; step++) {
      final adjusted = custom.copyWith(paragraphSpacing: step / 2);
      expect(BookStyle.fromJson(adjusted.toJson()).toMap(), adjusted.toMap());
    }
  });

  testWidgets(
      'a narrow quick panel resets one value or its group and undoes only those changes',
      (tester) async {
    await mount(tester, quickPanel());
    expect(find.text('Size & spacing · All books'), findsOneWidget);
    await tap(tester, find.byTooltip('Reset Paragraph Spacing to 1'));
    expect(Prefs().bookStyle.toMap(),
        custom.copyWith(paragraphSpacing: defaults.paragraphSpacing).toMap());
    await tap(tester, find.byTooltip('Undo'));
    expect(Prefs().bookStyle.toMap(), custom.toMap());

    await tap(tester, find.text('Reset group'));
    expect(
        Prefs().bookStyle.toMap(),
        custom
            .copyWith(
              fontSize: defaults.fontSize,
              lineHeight: defaults.lineHeight,
              paragraphSpacing: defaults.paragraphSpacing,
            )
            .toMap());
    await Prefs()
        .saveBookStyleToPrefs(Prefs().bookStyle.copyWith(columnThreshold: 800));
    await tap(tester, find.byTooltip('Undo'));
    expect(Prefs().bookStyle.toMap(),
        custom.copyWith(columnThreshold: 800).toMap());
    expect(tester.takeException(), isNull);
  });

  testWidgets('undo leaves subsequent edits in the same group intact',
      (tester) async {
    await mount(tester, quickPanel());
    await tap(tester, find.text('Reset group'));
    final font = tester.widget<Slider>(find.byType(Slider).first);
    font.onChanged!(2.2);
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Undo'));
    expect(Prefs().bookStyle.toMap(), custom.copyWith(fontSize: 2.2).toMap());
    expect(find.byTooltip('Undo'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'the narrow style dialog keeps independent margins and text undo actions',
      (tester) async {
    await mount(tester, dialog);
    await tap(tester, find.byTooltip('Reset Top Margin to 90'));
    expect(Prefs().bookStyle.toMap(),
        custom.copyWith(topMargin: defaults.topMargin).toMap());
    await tap(tester, find.byTooltip('Undo'));
    await tap(tester, find.text('Reset group').first);
    final marginsReset = custom.copyWith(
      sideMargin: defaults.sideMargin,
      topMargin: defaults.topMargin,
      bottomMargin: defaults.bottomMargin,
    );
    expect(Prefs().bookStyle.toMap(), marginsReset.toMap());
    await tap(tester, find.text('Reset group').last);
    expect(
        Prefs().bookStyle.toMap(),
        marginsReset
            .copyWith(
              indent: defaults.indent,
              letterSpacing: defaults.letterSpacing,
              fontWeight: defaults.fontWeight,
              headingFontSize: defaults.headingFontSize,
            )
            .toMap());
    await tap(tester, find.byTooltip('Undo').last);
    expect(Prefs().bookStyle.toMap(), marginsReset.toMap());
    await tap(tester, find.byTooltip('Undo'));
    expect(Prefs().bookStyle.toMap(), custom.toMap());
    expect(Prefs().customCSS, 'p { color: red; }');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'using book styles locks text controls while vertical margins stay adjustable',
      (tester) async {
    Prefs().useBookStyles = true;
    Prefs().writingMode = WritingModeEnum.verticalRl;
    await mount(tester, dialog);
    expect(
        tester
            .widgetList<Slider>(find.byType(Slider))
            .where((s) => s.onChanged != null),
        hasLength(3));
    expect(
        tester
            .widget<TextButton>(
                find.widgetWithText(TextButton, 'Reset group').last)
            .onPressed,
        isNull);
    await tap(tester, find.byTooltip('Reset Right Margin to 90'));
    expect(Prefs().bookStyle.toMap(),
        custom.copyWith(topMargin: defaults.topMargin).toMap());
    expect(Prefs().useBookStyles, isTrue);
    expect(Prefs().writingMode, WritingModeEnum.verticalRl);
    await mount(tester, quickPanel());
    expect(
        tester
            .widgetList<Slider>(find.byType(Slider))
            .every((s) => s.onChanged == null),
        isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'dragging a slider previews immediately and commits preferences once on release',
      (tester) async {
    final previews = <double>[];
    var prefNotifications = 0;
    void onPref() => prefNotifications++;
    Prefs().addListener(onPref);
    addTearDown(() => Prefs().removeListener(onPref));

    await mount(
      tester,
      BookStyleSliders(
        group: StyleGroup.sizeSpacing,
        onChanged: (style) => previews.add(style.fontSize),
      ),
    );
    final slider = find.byType(Slider).first;
    final rect = tester.getRect(slider);
    final startFont = Prefs().bookStyle.fontSize;

    final gesture = await tester.startGesture(rect.center);
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + rect.width * 0.25, rect.center.dy));
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + rect.width * 0.80, rect.center.dy));
    await tester.pump();

    expect(previews.length, greaterThanOrEqualTo(2));
    expect(previews.last, isNot(startFont));
    expect(
      tester.widget<Slider>(slider).value,
      closeTo(previews.last, 0.001),
    );
    expect(prefNotifications, 0);
    expect(Prefs().bookStyle.fontSize, startFont);

    await gesture.up();
    await tester.pumpAndSettle();

    expect(prefNotifications, 1);
    expect(Prefs().bookStyle.fontSize, closeTo(previews.last, 0.001));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'AppAppearance ignores 20 local preference edits and rebuilds on real appearance changes',
      (tester) async {
    var builds = 0;
    bool? lastReduced;
    final systemReduced = ValueNotifier<bool>(false);
    addTearDown(systemReduced.dispose);

    await tester.pumpWidget(
      provider.ChangeNotifierProvider<Prefs>.value(
        value: Prefs(),
        child: ValueListenableBuilder<bool>(
          valueListenable: systemReduced,
          builder: (_, reduced, __) => MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: AppAppearance(
              builder: (_, prefs, effectiveReduced) {
                builds++;
                lastReduced = effectiveReduced;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    expect(builds, 1);
    expect(lastReduced, isFalse);

    for (var i = 0; i < 20; i++) {
      await Prefs().saveBookStyleToPrefs(
        Prefs().bookStyle.copyWith(fontSize: 1.0 + (i % 10) * 0.1),
      );
      await tester.pump();
    }
    expect(builds, 1);

    await Prefs().saveLocaleToPrefs('zh-CN');
    await tester.pump();
    expect(builds, 2);

    await Prefs().saveThemeModeToPrefs('dark');
    await tester.pump();
    expect(builds, 3);

    await Prefs().saveThemeToPrefs(Colors.teal.toARGB32());
    await tester.pump();
    expect(builds, 4);

    Prefs().trueDarkMode = true;
    await tester.pump();
    expect(builds, 5);

    Prefs().eInkMode = true;
    await tester.pump();
    expect(builds, 6);
    expect(lastReduced, isTrue);

    Prefs().eInkMode = false;
    await tester.pump();
    expect(builds, 7);
    expect(lastReduced, isFalse);

    systemReduced.value = true;
    await tester.pump();
    expect(builds, 8);
    expect(lastReduced, isTrue);
  });

  testWidgets('font metadata parser caches SFNT names across StyleWidget rebuilds',
      (tester) async {
    Uint8List buildSfnt({required String en, required String zh}) {
      List<int> utf16be(String text) => [
            for (final unit in text.codeUnits) ...[
              (unit >> 8) & 0xFF,
              unit & 0xFF,
            ]
          ];
      final enBytes = utf16be(en);
      final zhBytes = utf16be(zh);
      final nameHeader = ByteData(6 + 2 * 12);
      nameHeader.setUint16(0, 0);
      nameHeader.setUint16(2, 2);
      nameHeader.setUint16(4, 6 + 2 * 12);
      // Record 0: Windows English (1033)
      nameHeader.setUint16(6, 3);
      nameHeader.setUint16(8, 1);
      nameHeader.setUint16(10, 1033);
      nameHeader.setUint16(12, 1);
      nameHeader.setUint16(14, enBytes.length);
      nameHeader.setUint16(16, 0);
      // Record 1: Windows Chinese (2052)
      nameHeader.setUint16(18, 3);
      nameHeader.setUint16(20, 1);
      nameHeader.setUint16(22, 2052);
      nameHeader.setUint16(24, 1);
      nameHeader.setUint16(26, zhBytes.length);
      nameHeader.setUint16(28, enBytes.length);

      final nameTable = Uint8List.fromList([
        ...nameHeader.buffer.asUint8List(),
        ...enBytes,
        ...zhBytes,
      ]);
      const nameOffset = 12 + 16;
      final sfntHeader = ByteData(nameOffset);
      sfntHeader.setUint32(0, 0x00010000);
      sfntHeader.setUint16(4, 1);
      // Table directory entry for 'name'
      sfntHeader.setUint8(12, 0x6E);
      sfntHeader.setUint8(13, 0x61);
      sfntHeader.setUint8(14, 0x6D);
      sfntHeader.setUint8(15, 0x65);
      sfntHeader.setUint32(20, nameOffset);
      sfntHeader.setUint32(24, nameTable.length);

      return Uint8List.fromList([
        ...sfntHeader.buffer.asUint8List(),
        ...nameTable,
        // Trailing dummy glyph bytes that should never be needed.
        ...List<int>.filled(4096, 0),
      ]);
    }

    clearFontNameCache();
    final dir = Directory.systemTemp.createTempSync('anx-font-cache-');
    final previousDocPath = documentPath;
    documentPath = dir.path;
    addTearDown(() {
      documentPath = previousDocPath;
      clearFontNameCache();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final fontDir = Directory('${dir.path}${sep}font')
      ..createSync(recursive: true);
    final fontFile = File('${fontDir.path}${sep}sample.ttf')
      ..writeAsBytesSync(buildSfnt(en: 'Sample Serif', zh: '样例宋体'));

    await Prefs().saveLocaleToPrefs('en');
    expect(getFontNameFromFile(fontFile), 'Sample Serif');
    expect(fontNameParseCount, 1);
    expect(getFontNameFromFile(fontFile), 'Sample Serif');
    expect(fontNameParseCount, 1);

    for (var i = 0; i < 4; i++) {
      await mount(tester, quickPanel());
    }
    expect(fontNameParseCount, 1);
    final fontMenu = tester.widget<DropdownMenu<FontModel>>(
      find.byType(DropdownMenu<FontModel>),
    );
    expect(
      fontMenu.dropdownMenuEntries.any((entry) => entry.label == 'Sample Serif'),
      isTrue,
    );

    await Prefs().saveLocaleToPrefs('zh');
    expect(getFontNameFromFile(fontFile), '样例宋体');
    expect(fontNameParseCount, 2);
    expect(getFontNameFromFile(fontFile), '样例宋体');
    expect(fontNameParseCount, 2);

    // Changing file contents invalidates cache by size/mtime.
    fontFile.writeAsBytesSync(buildSfnt(en: 'Updated Serif', zh: '新版宋体'));
    expect(getFontNameFromFile(fontFile), '新版宋体');
    expect(fontNameParseCount, 3);
  });
}
