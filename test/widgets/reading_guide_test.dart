import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/quick_prompt_chips.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Bookmarks extends Bookmark {
  @override
  Future<List<BookmarkModel>> build(int bookId) async => [];
}

class _History extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _History() : super(const AsyncData([]));

  @override
  AiChatHistoryEntry? findById(String id) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Chat extends AiChat {
  final requests = <(String, int?, AiScenario)>[];

  @override
  Stream<List<ChatMessage>> sendMessageStream(
    String message,
    WidgetRef widgetRef,
    bool isRegenerate, {
    required AiScenario scenario,
    required AiRoute route,
    bool organizeCurrentNotes = false,
    bool allowCompaction = false,
    Book? memoryBook,
    Set<String> selectedMemories = const {},
    Uint8List? imageBytes,
    int? bookId,
    String? bookTitle,
  }) async* {
    requests.add((message, bookId, scenario));
    yield [ChatMessage.humanText(message)];
  }
}

final _book = Book.mock();

Widget _app(Widget child) {
  return ProviderScope(
    overrides: [
      BookmarkProvider(_book.id).overrideWith(_Bookmarks.new),
      aiHistoryProvider.overrideWith((_) => _History()),
      aiChatProvider.overrideWith(_Chat.new),
      conversationBooksProvider
          .overrideWith((_) async => ConversationBooks([_book])),
    ],
    child: MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    Prefs().selectedAiService = 'guide';
    Prefs().saveAiProviders(const [
      AiProvider(
        id: 'guide',
        title: 'Guide',
        url: 'https://example.invalid',
        protocol: AiProtocol.openai,
        apiKeys: [AiApiKey(id: 'test', key: 'dummy')],
        model: 'text',
      ),
    ]);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
  });

  for (final pdf in [false, true]) {
    testWidgets(
        '${pdf ? 'PDF' : 'EPUB'} guide does not navigate or interrupt local search',
        (tester) async {
      final actions = <String>[];
      void close() => actions.add('close');
      void guide() => actions.add('guide');
      final search = PdfTextSearchSession(PdfViewerController());
      addTearDown(search.dispose);
      await tester.pumpWidget(_app(pdf
          ? PdfDrawer(
              bookId: _book.id,
              currentPage: 4,
              totalPages: 12,
              currentChapterHref: '',
              isDocumentReady: true,
              searchSession: search,
              searchStatus: PdfSearchUiStatus.idle,
              onGoToPage: (_) async => actions.add('page'),
              onGoToHref: (_) async => actions.add('href'),
              onGoToSearchMatch: (_) async => actions.add('search'),
              onStartSearch: (_) {},
              onCancelSearch: () {},
              onClearSearch: () {},
              onCloseDrawer: close,
              onReadingGuide: guide,
            )
          : TocWidget(
              epubPlayerKey: GlobalKey<EpubPlayerState>(),
              hideAppBarAndBottomBar: (_) {},
              closeDrawer: close,
              onReadingGuide: guide,
            )));
      await tester.pumpAndSettle();
      expect(actions, isEmpty);
      final button = find.text('Reading guide');
      await tester.tap(button);
      await tester.pump();
      expect(actions, ['close', 'guide']);
      final scope = ProviderScope.containerOf(tester.element(button));
      scope.read(tocSearchProvider.notifier).start('clue');
      await tester.pump();
      expect(button, findsNothing);
    });
  }

  testWidgets(
      'a guide from the in-book chat stays editable and keeps the reader’s question',
      (tester) async {
    final key = GlobalKey<AiChatStreamState>();
    await tester.pumpWidget(_app(Builder(
      builder: (context) => AiChatStream(
        key: key,
        readerBook: _book,
        bookId: _book.id,
        bookTitle: _book.title,
        quickPromptChips:
            buildDefaultAiQuickPromptChips(context, inReader: true),
      ),
    )));
    await tester.pumpAndSettle();
    final context = key.currentContext!;
    final l10n = L10n.of(context);
    expect(buildDefaultAiQuickPromptChips(context).map((c) => c.label),
        isNot(contains(l10n.aiReadingGuide)));
    final scope = ProviderScope.containerOf(context);
    const draft = 'I get stuck on long sentences.';
    await tester.enterText(find.byType(TextField), draft);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.tryAQuickPrompt));
    await tester.pumpAndSettle();
    final guide = find.text(l10n.aiReadingGuide);
    await tester.ensureVisible(guide);
    await tester.tap(guide);
    await tester.pumpAndSettle();
    expect(key.currentState!.inputController.text,
        '${l10n.aiReadingGuidePrompt} $draft');
    expect(scope.read(aiChatProvider).requireValue, isEmpty);
    await tester.enterText(find.byType(TextField), draft);
    key.currentState!.insertReadingGuide();
    await tester.pumpAndSettle();
    expect(key.currentState!.inputController.text,
        '${l10n.aiReadingGuidePrompt} $draft');
    expect(scope.read(aiChatProvider).requireValue, isEmpty);
    final chat = scope.read(aiChatProvider.notifier) as _Chat;
    expect(chat.requests, isEmpty);
    const edited = 'I get stuck on long sentences. Where could I start?';
    await tester.enterText(find.byType(TextField), edited);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(chat.requests, [(edited, _book.id, AiScenario.chat)]);
  });
}
