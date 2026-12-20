import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/reading_page/epub_page_input.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('EPUB wheel and Ctrl brackets work together on Windows',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().keyboardShortcutTurnPage = true;
    final controller = PageController(initialPage: 1);
    var menu = false;
    final keys = EpubPageInput(
        blocked: () => menu,
        next: () => controller.jumpToPage(controller.page!.round() + 1),
        previous: () => controller.jumpToPage(controller.page!.round() - 1));
    addTearDown(keys.dispose);
    addTearDown(controller.dispose);
    await t.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
            body: Focus(
          autofocus: true,
          onKeyEvent: (_, e) => e is KeyDownEvent && keys.onShortcut(e)
              ? KeyEventResult.handled
              : KeyEventResult.ignored,
          child: Column(children: [
            const TextField(),
            Expanded(
                child: Listener(
                    onPointerSignal: keys.onSignal,
                    child: PageView(
                        controller: controller,
                        physics: const NeverScrollableScrollPhysics(),
                        children: [
                          for (var i = 1; i <= 5; i++)
                            Center(child: Text('Page $i'))
                        ])))
          ]),
        ))));
    await t.pumpAndSettle();
    Future<void> wheel(double dy) async {
      await t.sendEventToBinding(PointerScrollEvent(
          position: const Offset(300, 300), scrollDelta: Offset(0, dy)));
    }

    Future<void> key(LogicalKeyboardKey k) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(k);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pump();
    }

    void page(int n) =>
        expect(find.text('Page $n').hitTestable(), findsOneWidget);
    page(2);
    await wheel(60);
    await wheel(60);
    await t.pump(const Duration(milliseconds: 100));
    page(3);
    await key(LogicalKeyboardKey.bracketLeft);
    page(2);
    await key(LogicalKeyboardKey.bracketRight);
    page(3);
    await wheel(-120);
    menu = true;
    await t.pump(const Duration(milliseconds: 100));
    page(3);
    await key(LogicalKeyboardKey.bracketLeft);
    page(3);
    menu = false;
    Prefs().pageTurnStyle = PageTurn.scroll;
    await wheel(-120);
    await t.pump(const Duration(milliseconds: 100));
    page(3);
    Prefs().pageTurnStyle = PageTurn.slide;
    Prefs().keyboardShortcutTurnPage = false;
    await key(LogicalKeyboardKey.bracketLeft);
    page(3);
    await wheel(-120);
    await t.pump(const Duration(milliseconds: 100));
    page(2);
    Prefs().keyboardShortcutTurnPage = true;
    await t.showKeyboard(find.byType(TextField));
    await wheel(120);
    await t.pump(const Duration(milliseconds: 100));
    await key(LogicalKeyboardKey.bracketRight);
    page(2);
  });
}
