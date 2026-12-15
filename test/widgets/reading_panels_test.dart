import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/widgets/ai/inline_companion.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/reading_page/translation_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({'translateTo': 'fr'});
    await Prefs().initPrefs();
    expect(Prefs().aiChatFontSize, 17.0);
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });

  Future<void> phone(WidgetTester tester, Widget content,
      {double scale = 1.65}) async {
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!),
      home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: Align(alignment: Alignment.bottomCenter, child: content)),
    )));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'Translation follows the chosen language once and keeps the excerpt collapsible',
      (tester) async {
    final calls = <String>[];
    final excerpt = 'Here we go. ' * 22;
    await phone(
        tester,
        SizedBox(
            width: 280,
            child: Row(children: [
              TranslationMenu(
                  content: excerpt,
                  contextText: 'Context',
                  decoration: const BoxDecoration(),
                  axis: Axis.horizontal,
                  translate: (text, {contextText}) {
                    calls.add('${Prefs().translateTo.code} $contextText');
                    return Text('Translated: ${calls.last}');
                  }),
            ])));
    await tester.pump(const Duration(milliseconds: 330));
    expect(calls, ['fr Context']);
    expect(tester.widget<Text>(find.text(excerpt)).maxLines, 2);
    await tester.tap(find.text(excerpt));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text(excerpt)).maxLines, isNull);
    await tester.tap(find.byKey(const ValueKey('selection-to')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English'));
    // MenuItemButton invokes its callback after dismissing the menu.
    await tester.pump();
    await tester.pump();
    expect(find.text('Translated: fr Context'), findsNothing);
    await tester.pump(const Duration(milliseconds: 340));
    expect(calls, ['fr Context', 'en Context']);
    expect(find.text('Translated: en Context'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings have a persistent close action and a resizable panel',
      (tester) async {
    final session = EpubTranslationSession(1);
    await phone(
        tester,
        ReaderTranslationButton(
            book: Book.mock(),
            session: session,
            quickRow: true,
            onChanged: ({bool resetCache = false}) {}));
    await tester.tap(find.byKey(const ValueKey('reader-translate-options')));
    await tester.pumpAndSettle();
    final list = find.byType(ListView);
    final original = tester.getSize(list).height;
    await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
    await tester.pumpAndSettle();
    expect(tester.getSize(list).height, greaterThan(original));
    await tester.drag(list, const Offset(0, -800));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.byType(ReaderPanel), findsNothing);
    expect(session.running, isFalse);
  });

  testWidgets(
      'Follow-up stays visible with long answers, landscape and keyboard',
      (tester) async {
    await phone(
        tester,
        ReaderPanel(
            child: InlineCompanion(
          book: Book.mock(),
          quote: const AiReadingQuoteContext(
              bookId: 1,
              bookTitle: 'Demo',
              selectedText: 'Excerpt',
              cfi: 'cfi'),
          onExpand: (_) {},
          onClose: () {},
          allowMemory: true,
          loadNearby: () async => [],
          generate: (_) => Stream.value('Answer ' * 500),
        )));
    final field = find.byType(TextField);
    await tester.enterText(field, 'Why?');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(680));
    await tester.enterText(field, 'Follow up');
    tester.view.physicalSize = const Size(640, 320);
    tester.view.viewInsets = const FakeViewPadding(bottom: 218);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(102));
    expect(find.text('Follow up'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
