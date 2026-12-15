import 'dart:async';
import 'dart:io';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/inline_companion.dart';
import 'package:anx_reader/widgets/context_menu/excerpt_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

Future<void> _show(
  WidgetTester tester, {
  required Stream<String> Function(List<ChatMessage>) generate,
  Future<List<String>> Function()? nearby,
  ValueChanged<AiReadingQuoteContext>? expand,
  ValueChanged<AiReadingQuoteContext>? compare,
  ValueChanged<BookNote>? save,
}) async {
  await tester.pumpWidget(_app(SizedBox(
    width: 320,
    child: InlineCompanion(
      book: Book.mock(),
      quote: _quote,
      contextText: 'nearby reader text',
      onExpand: expand ?? (_) {},
      onCompareQuestions: compare,
      onNoteSaved: save,
      onClose: () {},
      loadNearby: nearby ?? () async => ['first paragraph', 'next paragraph'],
      generate: generate,
    ),
  )));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({'translateTo': 'fr'});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });

  test('saving preserves the selection and appends to a handwritten note',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('anx_inline_');
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final original = await saveInlineReply(_quote, 'My note');
    original.type = 'underline';
    await bookNoteDao.updateBookNoteById(original);
    final appended = await saveInlineReply(_quote, 'A reply');
    expect(appended.id, original.id);
    final saved = await bookNoteDao.selectBookNoteById(original.id!);
    expect(saved.readerNote, 'My note\n\n---\nA reply');
    expect(saved.type, 'underline');
    expect(saved.content, _quote.selectedText);
    expect(saved.cfi, _quote.cfi);
    expect(saved.chapter, _quote.chapterTitle);
    expect(saved.createTime, original.createTime);
  });

  testWidgets('Selection controls work locally, without flagging questions',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, true);
    var taps = 0;
    await tester.pumpWidget(_app(Row(children: [
      ExcerptMenu(
        annoCfi: _quote.cfi!,
        annoContent: _quote.selectedText!,
        onClose: () {},
        footnote: false,
        decoration: const BoxDecoration(),
        toggleTranslationMenu: (_) {},
        openCompanion: () => fail('Should not open a chat'),
        selection: ReadingSelection(_quote, (base, action) async {
          expect(base, _quote.cfi);
          expect(action, 'sentence');
          return {'cfi': 'expanded', 'text': 'A whole sentence.'};
        }),
        onRangeChanged: (_) => taps++,
        toggleSearchMenu: ({show, query}) {},
        onNoteCreated: (_) {},
        axis: Axis.horizontal,
        reverse: false,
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

    AiReadingQuoteContext? compared;
    await _show(
      tester,
      generate: (_) => fail('Should not request AI'),
      nearby: () => fail('Should not index'),
      compare: (quote) => compared = quote,
    );
    await tester.tap(find.text('Compare with earlier questions'));
    expect(compared?.selectedText, _quote.selectedText);
    expect(compared?.cfi, _quote.cfi);
    expect(Prefs().shouldShowHint(HintKey.aiDataSharingConsent), isTrue);
  });

  testWidgets('consent and opening never start indexing or generation',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, true);
    var lookups = 0;
    final requests = <List<ChatMessage>>[];
    AiReadingQuoteContext? expanded;
    await _show(
      tester,
      nearby: () async {
        lookups++;
        return ['first paragraph', 'next paragraph'];
      },
      generate: (messages) {
        requests.add(messages);
        return Stream.value('<think>hidden</think>Answer ${requests.length}');
      },
      expand: (quote) => expanded = quote,
    );
    expect(find.text('Explain'), findsNothing);
    await tester.tap(find.text('I Understand and Agree'));
    await tester.pumpAndSettle();
    expect(lookups, 0);
    expect(requests, isEmpty);
    await tester.tap(find.text('Explain'));
    await tester.pumpAndSettle();
    expect(requests.single[1].contentAsString, contains('a small seed'));
    expect(requests.single[1].contentAsString, contains('first paragraph'));
    expect(requests.single[1].contentAsString, contains('next paragraph'));
    expect(find.text('Answer 1'), findsOneWidget);
    expect(find.textContaining('hidden'), findsNothing);

    await tester.enterText(find.byType(TextField), 'What happens next?');
    await tester.tap(find.byTooltip('Send question'));
    await tester.pumpAndSettle();
    expect(lookups, 1);
    expect(requests.last.last.contentAsString, 'What happens next?');
    expect(requests.last.whereType<AIChatMessage>().single.content, 'Answer 1');
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.tap(find.byTooltip('Open full chat'));
    await tester.pumpAndSettle();
    expect(expanded!.cfi, _quote.cfi);
    expect(expanded!.inlineTurns.last.answer, 'Answer 2');
    expect(expanded!.inlineDraft, 'draft');
    expect(requests.length, 2);
  });

  testWidgets('translation uses reader target and retries with local context',
      (tester) async {
    Prefs().translateTo = LangListEnum.french;
    final prompts = <List<ChatMessage>>[];
    await _show(
      tester,
      nearby: () async => throw StateError('unavailable'),
      generate: (messages) {
        prompts.add(messages);
        return Stream.value(
            prompts.length == 1 ? 'Error: timeout' : 'une petite graine');
      },
    );
    await tester.tap(find.text('Translate'));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(prompts.single.first.contentAsString, contains('into fr'));
    expect(prompts.single[1].contentAsString, contains('nearby reader text'));
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('une petite graine'), findsOneWidget);
    expect(prompts.last.whereType<AIChatMessage>(), isEmpty);
  });

  testWidgets('stop cancels the subscription and discards partial answers',
      (tester) async {
    final stream = StreamController<String>();
    addTearDown(() {
      unawaited(stream.close());
    });
    await _show(tester, generate: (_) => stream.stream, save: (_) {});
    await tester.tap(find.text('Example'));
    await tester.pump();
    stream.add('unfinished');
    await tester.pump();
    expect(find.text('unfinished'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(stream.hasListener, isFalse);
    expect(find.text('unfinished'), findsNothing);
    expect(find.text('Save to Note'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('cancelling while locating neighbours prevents an AI call',
      (tester) async {
    final lookup = Completer<List<String>>();
    var calls = 0;
    await _show(tester,
        nearby: () => lookup.future,
        generate: (_) {
          calls++;
          return Stream.value('response');
        });
    await tester.tap(find.text('Explain'));
    await tester.pump();
    await tester.tap(find.byTooltip('Cancel'));
    lookup.complete(['previous paragraph']);
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('full chat receives completed turns as a fresh conversation',
      (tester) async {
    final quote = _quote.copyWith(
      inlineTurns: [
        (question: 'Explain', answer: 'First answer'),
        (question: 'Why?', answer: 'Second answer'),
      ],
      inlineDraft: 'draft question',
    );
    await tester.pumpWidget(_app(AiChatStream(initialQuoteContext: quote)));
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    final messages = container.read(aiChatProvider).requireValue;
    expect(messages.map(chatMessageDisplayContent), [
      _quote.buildPromptEnvelope('Explain'),
      'First answer',
      'Why?',
      'Second answer',
    ]);
    expect(find.text('draft question'), findsOneWidget);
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
    expect(find.byType(InlineCompanion), findsNothing);
    expect(dismissed, isTrue);
    expect(expanded!.cfi, anchor);
    expect(expanded!.pageNumber, 3);
    expect(expanded!.selectedText, 'A PDF selection');
  });
}
