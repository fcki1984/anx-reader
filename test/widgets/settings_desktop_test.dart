import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/cupertino.dart' show CupertinoSliverNavigationBar;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as app;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);
  final detail = find.byType(SettingsPageBody);
  final categories = find.byType(SettingsPageBuilder);
  Finder category(String title) =>
      find.widgetWithText(SettingsPageBuilder, title);
  final content = find
      .descendant(
          of: find.byType(AppearanceSetting), matching: find.byType(Scrollable))
      .first;
  Future<L10n> open(WidgetTester t, Size size, {double scale = 1}) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    await t.pumpWidget(app.ChangeNotifierProvider<Prefs>.value(
      value: Prefs(),
      child: ProviderScope(
        child: MaterialApp(
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          // Reproduce the app's non-Android default.
          scrollBehavior: const MaterialScrollBehavior()
              .copyWith(physics: const BouncingScrollPhysics()),
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!),
          home: const SettingsPage(),
        ),
      ),
    ));
    await t.pumpAndSettle();
    return L10n.of(t.element(find.byType(SettingsPage)));
  }

  Future<void> resize(WidgetTester t, double width,
      {double height = 680}) async {
    t.view.physicalSize = Size(width, height);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  Future<void> escape(WidgetTester t) async {
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  testWidgets('Windows keeps local backups reachable from Anx Cloud',
      (t) async {
    final l = await open(t, const Size(1024, 690));
    final cloud = category('Anx Cloud');
    expect(category(l.settingsSync), findsNothing);
    await t.tap(cloud);
    await t.pumpAndSettle();
    for (final width in [1024.0, 480.0]) {
      await resize(t, width);
      expect(t.widget<SettingsPageBody>(detail).title, 'Anx Cloud');
      expect(find.text(l.cloudConnect).hitTestable(), findsOneWidget);
      expect(find.text(l.restoreBackup).hitTestable(), findsOneWidget);
      expect(find.text(l.exportAndImportExport).hitTestable(), findsOneWidget);
      expect(find.text(l.exportAndImportImport).hitTestable(), findsOneWidget);
      expect(find.byIcon(Icons.cloud_off_outlined), findsNothing);
      expect(find.byType(Switch), findsNothing);
    }
    await escape(t);
    expect(detail, findsNothing);
    expect(cloud.hitTestable(), findsOneWidget);
  }, variant: windows);

  testWidgets(
      'A narrow Windows settings window retains its selected detail and focus',
      (t) async {
    final l = await open(t, const Size(1440, 680));
    final comic = category(l.comicReadingDefaults);
    expect(t.getSize(categories.first).width, inInclusiveRange(208, 312));
    await t.tap(comic);
    await t.pumpAndSettle();
    final settings = t.state(find.byType(ComicSettings));
    final slider = find.byType(Slider);
    await t.tap(slider);
    await t.pumpAndSettle();
    final value = t.widget<Slider>(slider).value;
    for (final width in [1000.0, 540.0, 1440.0, 470.0]) {
      await resize(t, width);
      expect(t.state(find.byType(ComicSettings)), same(settings));
      expect(t.widget<Slider>(slider).value, value);
      expect(t.widget<SettingsPageBody>(detail).title, l.comicReadingDefaults);
      expect(
          find.descendant(
              of: detail, matching: find.text(l.comicReadingDefaults)),
          findsOneWidget);
      expect(comic, width < 600 ? findsNothing : findsOneWidget);
      expect(find.byType(CupertinoSliverNavigationBar), findsNothing);
    }
    await escape(t);
    expect(detail, findsNothing);
    expect(comic.hitTestable(), findsOneWidget);
    final tile = find.descendant(of: comic, matching: find.byType(ListTile));
    expect(t.widget<ListTile>(tile).focusNode?.hasPrimaryFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.byType(ComicSettings), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(detail, findsNothing);
    expect(t.widget<ListTile>(tile).focusNode?.hasPrimaryFocus, isTrue);
    expect(Navigator.of(t.element(comic)).canPop(), isFalse);
  }, variant: windows);

  testWidgets(
      'Windows wheel and reading position stay with the pane under the pointer',
      (t) async {
    final l = await open(t, const Size(1000, 420));
    final list = Scrollable.of(t.element(category(l.settingsAppearance)));
    final page = t.state<ScrollableState>(content);
    Future<void> wheel(Offset point, double delta) async {
      await t.sendEventToBinding(
          PointerScrollEvent(position: point, scrollDelta: Offset(0, delta)));
      await t.pumpAndSettle();
    }

    expect(list.position.physics, isNot(isA<BouncingScrollPhysics>()));
    await wheel(const Offset(90, 200), 96);
    expect(list.position.pixels, closeTo(96, .1));
    expect(page.position.pixels, 0);
    await wheel(const Offset(580, 228), 141);
    expect(page.position.pixels, closeTo(141, .1));
    expect(list.position.pixels, closeTo(96, .1));
    await resize(t, 520, height: 420);
    expect(t.state<ScrollableState>(content), same(page));
    expect(page.position.pixels, closeTo(141, .1));
    await resize(t, 1440, height: 420);
    expect(page.position.pixels, closeTo(141, .1));
    expect(Scrollable.of(t.element(categories.first)).position.pixels,
        closeTo(96, .1));
    await t.tap(category(l.comicReadingDefaults));
    await t.pumpAndSettle();
    expect(find.byType(ComicSettings), findsOneWidget);
    await t.ensureVisible(category(l.settingsAppearance));
    await t.pumpAndSettle();
    await t.tap(category(l.settingsAppearance));
    await t.pumpAndSettle();
    expect(t.state<ScrollableState>(content).position.pixels, closeTo(141, .1));
    expect(t.takeException(), isNull);
  }, variant: windows);

  testWidgets(
      'Windows detail routes, menus and editor Escape stay within settings',
      (t) async {
    final l = await open(t, const Size(1000, 680));
    final item = category(l.settingsAppearance);
    await t.tap(item);
    await t.pumpAndSettle();
    final original = t.state(find.byType(AppearanceSetting));
    final context = t.element(detail);
    final nav = Navigator.of(context);
    expect(nav, isNot(same(Navigator.of(context, rootNavigator: true))));
    showSettingsSheet(
        context,
        (ctx) => Scaffold(
            appBar: AppBar(title: const Text('Preview')),
            body: const TextField()));
    await t.pumpAndSettle();
    expect(item.hitTestable(), findsOneWidget);
    expect(find.text('Preview'), findsOneWidget);
    expect(find.byType(CupertinoSliverNavigationBar), findsNothing);
    await t.enterText(find.byType(TextField), 'Draft');
    await t.pumpAndSettle();
    final editor = t.state<EditableTextState>(find.byType(EditableText));
    await resize(t, 530);
    expect(t.state<EditableTextState>(find.byType(EditableText)), same(editor));
    expect(editor.widget.controller.text, 'Draft');
    expect(editor.widget.focusNode.hasPrimaryFocus, isTrue);
    showDialog<void>(
        context: t.element(find.byType(TextField)),
        builder: (_) => const AlertDialog(content: Text('Only this dialog')));
    await t.pumpAndSettle();
    await escape(t);
    expect(find.text('Only this dialog'), findsNothing);
    expect(find.text('Preview'), findsOneWidget);
    await t.tap(find.byType(TextField));
    await t.pumpAndSettle();
    await t.tap(find.byType(TextField),
        kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await t.pumpAndSettle();
    expect(editor.selectionOverlay?.toolbarIsVisible, isTrue);
    await escape(t);
    expect(editor.selectionOverlay?.toolbarIsVisible ?? false, isFalse);
    expect(find.text('Draft'), findsOneWidget);
    expect(find.text('Preview'), findsOneWidget);
    await t.tap(find.byType(TextField));
    await t.pumpAndSettle();
    t.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'Draft',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    ));
    await t.pump();
    await escape(t);
    expect(editor.widget.focusNode.hasPrimaryFocus, isTrue);
    expect(find.text('Preview'), findsOneWidget);
    t.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'Draft', selection: TextSelection.collapsed(offset: 5)));
    await t.pump();
    await escape(t);
    expect(editor.widget.focusNode.hasFocus, isFalse);
    expect(find.text('Draft'), findsOneWidget);
    await escape(t);
    expect(find.text('Preview'), findsNothing);
    expect(t.state(find.byType(AppearanceSetting)), same(original));
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(item.hitTestable(), findsOneWidget);
    expect(detail, findsNothing);
  }, variant: windows);

  testWidgets(
      'Switching Windows categories respects a child veto and closes only its own routes',
      (t) async {
    final l = await open(t, const Size(1000, 680));
    final nav = Navigator.of(t.element(detail));
    final allowed = ValueNotifier(false);
    addTearDown(allowed.dispose);
    var attempts = 0;
    var exits = 0;
    nav.push<void>(settingsRoute(
      ValueListenableBuilder<bool>(
        valueListenable: allowed,
        builder: (_, canPop, child) => PopScope<void>(
          canPop: canPop,
          onPopInvokedWithResult: (popped, _) {
            if (popped) {
              exits++;
            } else {
              attempts++;
            }
          },
          child: child!,
        ),
        child: const Scaffold(body: Text('Pending edit')),
      ),
      context: t.element(detail),
    ));
    await t.pumpAndSettle();
    final comic = category(l.comicReadingDefaults);
    await t.tap(comic);
    await t.pumpAndSettle();
    expect((attempts, exits), (1, 0));
    expect(find.text('Pending edit'), findsOneWidget);
    expect(find.byType(ComicSettings), findsNothing);
    allowed.value = true;
    await t.pumpAndSettle();
    await t.tap(comic);
    await t.pumpAndSettle();
    expect((attempts, exits), (1, 1));
    expect(find.text('Pending edit'), findsNothing);
    expect(find.byType(ComicSettings), findsOneWidget);
    await escape(t);
    expect(
        t
            .widget<ListTile>(
                find.descendant(of: comic, matching: find.byType(ListTile)))
            .focusNode
            ?.hasPrimaryFocus,
        isTrue);
    expect(nav.canPop(), isFalse);
  }, variant: windows);

  testWidgets(
      'Narrow Windows opens one category at a time even with larger text',
      (t) async {
    final l = await open(t, const Size(480, 610), scale: 1.5);
    expect(detail, findsNothing);
    final item = category(l.settingsAppearance);
    for (var i = 0; i < 3; i++) {
      await t.tap(item);
      await t.pumpAndSettle();
      expect(find.byType(AppearanceSetting), findsOneWidget);
      expect(find.byType(CupertinoSliverNavigationBar), findsNothing);
      await escape(t);
      expect(item.hitTestable(), findsOneWidget);
      expect(detail, findsNothing);
    }
    await resize(t, 1000);
    expect(item.hitTestable(), findsOneWidget);
    expect(detail, findsOneWidget);
    // The focused row will disappear as the window narrows. Keyboard-only
    // users must still be able to leave the remaining detail.
    await escape(t);
    final tile = find.descendant(of: item, matching: find.byType(ListTile));
    expect(t.widget<ListTile>(tile).focusNode?.hasPrimaryFocus, isTrue);
    await resize(t, 520);
    expect(item, findsNothing);
    await escape(t);
    expect(item.hitTestable(), findsOneWidget);
    expect(t.widget<ListTile>(tile).focusNode?.hasPrimaryFocus, isTrue);
    expect(t.takeException(), isNull);
  }, variant: windows);
}
