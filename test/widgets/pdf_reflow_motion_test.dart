import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'pdf_motion_fixture.dart';

void main() {
  final second = StringBuffer('BT\n/F1 10 Tf\n40 810 Td\n');
  for (var i = 0; i < 44; i++) {
    second.writeln(
        '(Line $i. This is a long PDF page to read in reflow mode.) Tj\n0 -18 Td');
  }
  second.writeln('ET');
  final fixture = PdfMotionFixture(page: 2, secondPage: second.toString());
  testWidgets('PDF reflow keeps its place across AI popup, splits and Back',
      (t) async {
    final prefs = Prefs();
    final sample = fixture.book;
    final reduced = await fixture.mountReader(t, const Size(800, 600));
    final route = ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => PdfReadingPage(book: sample, initialThemes: const []));
    try {
      navigatorKey.currentState!.push(route);
      final viewer = find.byType(PdfViewer);
      PdfViewerController pdf() => t.widget<PdfViewer>(viewer).controller!;
      await waitForPdf(
          t,
          () =>
              viewer.evaluate().isNotEmpty &&
              pdf().isReady &&
              pdf().visibleRenderState.value == PdfVisibleRenderState.ready);
      await t.pump(const Duration(milliseconds: 350));
      expect(pdf().pageNumber, 2);
      final reflow = find.byType(PdfReflowSheet);
      final body = find.descendant(of: reflow, matching: find.byType(ListView));
      final chat = find.byType(AiChatStream);
      final ask = find.descendant(
          of: reflow, matching: find.byIcon(Icons.auto_awesome));
      Future<void> settle() async {
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();
      }

      Future<void> openReflow() async {
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await settle();
        await t.tap(find.byIcon(Icons.color_lens));
        await settle();
        t.widget<PdfStylePanel>(find.byType(PdfStylePanel)).onOpenReflow();
        await waitForPdf(t, () => ask.evaluate().isNotEmpty);
        await settle();
      }

      Future<void> openChat() async {
        await t.tap(ask);
        await settle();
        expect(chat, findsOneWidget);
        final quote = t.widget<AiChatStream>(chat).initialQuoteContext!;
        expect(quote.pageNumber, 2);
        expect(quote.selectedText, contains('Line 0.'));
        await waitForPdf(
            t,
            () => find
                .descendant(of: chat, matching: find.byType(Scaffold))
                .evaluate()
                .isNotEmpty);
      }

      await openReflow();
      for (final (mode, side, size) in [
        (
          AiChatDisplayMode.popup,
          AiPanelPositionEnum.right,
          const Size(800, 600)
        ),
        (
          AiChatDisplayMode.popup,
          AiPanelPositionEnum.right,
          const Size(390, 800)
        ),
        (
          AiChatDisplayMode.split,
          AiPanelPositionEnum.right,
          const Size(680, 600)
        ),
        (
          AiChatDisplayMode.split,
          AiPanelPositionEnum.bottom,
          const Size(800, 440)
        ),
      ]) {
        prefs.aiChatDisplayMode = mode;
        prefs.aiPanelPosition = side;
        t.view.physicalSize = size;
        await settle();
        final state = t.state(reflow);
        final scroll = t.widget<ListView>(body).controller!;
        expect(scroll.position.maxScrollExtent, greaterThan(300));
        final position = scroll.position;
        scroll.jumpTo(position.maxScrollExtent * .45);
        await settle();
        final offset = scroll.offset;
        expect(offset, greaterThan(100));
        void samePlace() {
          expect(reflow, findsOneWidget, reason: '$mode $side');
          expect(t.state(reflow), same(state));
          expect(t.widget<ListView>(body).controller, same(scroll));
          expect(scroll.position, same(position));
          expect(scroll.offset, closeTo(offset, 1));
          expect(pdf().pageNumber, 2);
        }

        var previewDone = true;
        if (mode == AiChatDisplayMode.split &&
            side == AiPanelPositionEnum.right) {
          previewDone = false;
          t
              .widget<PdfReflowSheet>(reflow)
              .onCompareOriginal!()
              .whenComplete(() => previewDone = true);
        }
        await openChat();
        await waitForPdf(t, () => previewDone);
        expect(find.byType(Dialog), findsNothing);
        samePlace();
        final openOffset = scroll.offset;
        expect(find.byKey(const ValueKey('pdf-split-divider')),
            mode == AiChatDisplayMode.split ? findsOneWidget : findsNothing);
        await t.binding.handlePopRoute();
        await settle();
        expect(chat, findsNothing);
        samePlace();
        debugPrint('PDF reflow ${mode.name} ${side.name} $size, page 2 '
            'offset $offset -> $openOffset -> ${scroll.offset}');
        expect(t.takeException(), isNull);
      }

      await t.binding.handlePopRoute();
      await settle();
      expect(reflow, findsNothing);
      expect(route.isCurrent, isTrue);
      expect(pdf().pageNumber, 2);

      reduced.value = true;
      await openReflow();
      final scroll = t.widget<ListView>(body).controller!;
      scroll.jumpTo(180);
      await openChat();
      t.widget<AiChatStream>(chat).onOpenPassage!(const BookPassage(
          text: 'Unavailable passage', chapter: 'Page 1', locator: 'stale'));
      await settle();
      expect(chat, findsNothing);
      expect(reflow, findsOneWidget);
      expect(scroll.offset, closeTo(180, 1));
      expect(pdf().pageNumber, 2);
      await t.pump(const Duration(seconds: 5));

      await openChat();
      const text = 'Anx Reader Native PDFium Page One';
      t.widget<AiChatStream>(chat).onOpenPassage!(BookPassage(
          text: text,
          chapter: 'Page 1',
          locator: PdfLocator.encodeSelectionAnchor(
              startPage: 1, startOffset: 0, endOffset: text.length)));
      await waitForPdf(
          t, () => pdf().pageNumber == 1 && reflow.evaluate().isEmpty);
      await settle();
      expect(chat, findsNothing);
      expect(route.isCurrent, isTrue);
      expect(pdf().pageNumber, 1);
      await t.binding.handlePopRoute();
      await settle();
      expect(viewer, findsNothing);
    } finally {
      await disposePdfReader(t);
    }
  });

  testWidgets('Narrow PDF reflow controls leave room for large text',
      (t) async {
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(
        body: SizedBox(
          width: 320,
          height: 300,
          child: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
            child: PdfReflowSheet(
              initialPage: 2,
              totalPages: 3,
              initialFontSize: 18,
              colorMode: PdfColorMode.original,
              onAskAi: (_) {},
              onOrderChanged: (_) {},
              onCompareOriginal: () async {},
              onFontSizeChanged: (_) {},
              onPageChanged: (_) async {},
              loadPageParagraphs: (_) async => ['Reading text'],
            ),
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(t.getSize(find.byType(ListView)).height, greaterThan(0));
    expect(find.byIcon(Icons.auto_awesome).hitTestable(), findsOneWidget);
    final l10n = L10n.of(t.element(find.byType(PdfReflowSheet)));
    expect(find.byTooltip(l10n.pdfReflowLimitations), findsOneWidget);
  });
}
