import 'package:anx_reader/widgets/context_menu/selection_scope.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/widgets/context_menu/excerpt_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _quote = AiReadingQuoteContext(
  bookId: 1,
  bookTitle: 'Mock Book',
  chapterTitle: 'Chapter A',
  selectedText: 'a small seed',
  cfi: 'epubcfi(/6/2!/4/2:5)',
);

Widget _app(Widget child) => ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({'translateTo': 'fr'});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });

  testWidgets('Selection controls work locally, without flagging questions',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, true);
    var taps = 0;
    await tester.pumpWidget(_app(Column(children: [
      ExcerptMenu(
        owner: null,
        expanded: false,
        onExpand: (_) {},
        annoCfi: _quote.cfi!,
        annoContent: _quote.selectedText!,
        onClose: () {},
        footnote: false,
        toggleTranslationMenu: (_) {},
        openCompanion: () => fail('Should not open a chat'),
        selection: ReadingSelection(_quote, (base, action) async {
          expect(base, _quote.cfi);
          expect(action, 'sentence');
          return {'cfi': 'expanded', 'text': 'A whole sentence.'};
        }),
        onRangeChanged: (_) => taps++,
        toggleSearchMenu: ({show, query}) {},
      ),
    ])));
    await tester.pumpAndSettle();
    expect(find.text('Flag question'), findsNothing);
    expect(find.text('Mark'), findsOneWidget);
    expect(find.byIcon(Icons.headphones), findsNothing);
    await tester.tap(find.text('Sentence'));
    await tester.pump();
    expect(taps, 1);
    expect(find.byType(TextField), findsNothing);

    expect(Prefs().shouldShowHint(HintKey.aiDataSharingConsent), isTrue);
  });

  testWidgets(
      'PDF selection opens book chat directly and preserves its exact anchor',
      (tester) async {
    final anchor = PdfLocator.encodeSelectionAnchor(
      startPage: 3,
      startOffset: 4,
      endPage: 3,
      endOffset: 21,
    );
    AiReadingQuoteContext? expanded;
    var dismissed = false;
    await tester.pumpWidget(_app(PdfContextMenuOverlay(
      book: Book.mock(),
      selectedText: 'A PDF selection',
      anchorCfi: anchor,
      chapterTitle: 'PDF chapter',
      anchorPoint: const Offset(240, 100),
      viewportSize: const Size(800, 600),
      onAskAi: (quote) => expanded = quote,
      onNoteSaved: (_) {},
      onNoteDeleted: (_) {},
      onNarrateFromHere: (_) async {},
      onDismiss: () => dismissed = true,
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI'));
    await tester.pumpAndSettle();
    expect(dismissed, isTrue);
    expect(expanded!.cfi, anchor);
    expect(expanded!.pageNumber, 3);
    expect(expanded!.selectedText, 'A PDF selection');
  });
}
