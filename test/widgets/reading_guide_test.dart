import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/quick_prompt_chips.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/widgets/reading_page/widgets/reading_guide_button.dart';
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

class _Guide extends ReadingGuideService {
  String? saved;
  int calls = 0;
  bool fail = false;

  @override
  Future<String?> read(Book book) async => saved;

  @override
  Future<String> generate(Book book, List<TocItem> toc, String locale) async {
    calls++;
    if (fail) throw StateError('offline');
    return saved = 'Try reading section $calls first.';
  }
}

final _book = Book.mock();

Widget _app(Widget child) {
  return ProviderScope(
    overrides: [
      BookmarkProvider(_book.id).overrideWith(_Bookmarks.new),
      aiHistoryProvider.overrideWith((_) => _History()),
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
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
  });

  for (final pdf in [false, true]) {
    testWidgets(
        '${pdf ? 'PDF' : 'EPUB'} guide does not navigate or interrupt local search',
        (tester) async {
      final actions = <String>[];
      void close() => actions.add('close');
      void guide(List<TocItem> items) =>
          actions.add('guide ${items.first.label}');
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
      final scope = ProviderScope.containerOf(tester.element(button));
      scope.read(bookTocProvider.notifier).setToc([
        TocItem(
            id: '1',
            href: 'one.html',
            label: 'New chapter',
            subitems: const [],
            level: 0,
            startPage: 1,
            startPercentage: 0),
      ]);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pump();
      expect(actions, ['guide New chapter']);
      scope.read(tocSearchProvider.notifier).start('clue');
      await tester.pump();
      expect(button, findsNothing);
    });
  }

  testWidgets(
      'a guide generates once, reopens and retries without touching another conversation',
      (tester) async {
    final key = GlobalKey<AiChatStreamState>();
    final guide = _Guide();
    await tester.pumpWidget(_app(Builder(
      builder: (context) => Column(children: [
        ReadingGuideButton(
            onPressed: () =>
                showReadingGuide(context, _book, const [], service: guide)),
        Expanded(
            child: AiChatStream(
          key: key,
          readerBook: _book,
          bookId: _book.id,
          bookTitle: _book.title,
          quickPromptChips: buildDefaultAiQuickPromptChips(context),
        )),
      ]),
    )));
    await tester.pumpAndSettle();
    final context = key.currentContext!;
    final l10n = L10n.of(context);
    expect(buildDefaultAiQuickPromptChips(context).map((c) => c.label),
        isNot(contains(l10n.aiReadingGuide)));
    final scope = ProviderScope.containerOf(context);
    final chat = scope.read(aiChatProvider.notifier);
    chat.restore([ChatMessage.humanText('Previous topic')],
        sessionId: 'original');
    await tester.pumpAndSettle();
    const draft = 'I get stuck on long sentences.';
    await tester.enterText(find.byType(TextField), draft);
    expect(guide.calls, 0);
    for (final _ in [1, 2]) {
      await tester.tap(find.text(l10n.aiReadingGuide));
      await tester.pumpAndSettle();
      expect(guide.calls, 1);
      expect(find.text('Try reading section 1 first.'), findsOneWidget);
      await tester.tap(find.byType(CloseButton).last);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text(l10n.aiReadingGuide));
    await tester.pumpAndSettle();
    guide.fail = true;
    await tester.tap(find.text(l10n.aiRegenerate));
    await tester.pumpAndSettle();
    expect(find.text('Try reading section 1 first.'), findsOneWidget);
    expect(find.text(l10n.aiReadingGuideFailed), findsOneWidget);
    guide.fail = false;
    await tester.tap(find.text(l10n.commonRetry));
    await tester.pumpAndSettle();
    expect(find.text('Try reading section 3 first.'), findsOneWidget);
    await tester.tap(find.byType(CloseButton).last);
    await tester.pumpAndSettle();
    expect(key.currentState!.inputController.text, draft);
    expect(chat.currentSessionId, 'original');
    expect(scope.read(aiChatProvider).requireValue.single.contentAsString,
        'Previous topic');
  });
}
