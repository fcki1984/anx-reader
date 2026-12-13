import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/writing_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/style_settings.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
}
