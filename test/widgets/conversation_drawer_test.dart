import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/services.dart';
import 'dart:convert';
import 'dart:async';

import 'package:anx_reader/page/settings_page/subpage/ai_chat_page.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiChatHistoryEntry _entry(
  String id, {
  int? bookId,
  String? key,
  String? bookTitle,
  String? title,
  String? answer,
}) =>
    AiChatHistoryEntry(
      id: id,
      updatedAt: 1,
      createdAt: 1,
      completed: true,
      bookTitle: bookTitle,
      bookKey: key,
      bookId: bookId,
      serviceId: 'offline',
      model: 'model',
      generatedTitle: title ?? id,
      sentAt: {0: DateTime(2026, 1, 1, 18, 43).millisecondsSinceEpoch},
      messages: [
        ChatMessage.humanText('Question'),
        ChatMessage.ai(answer ?? 'Reply'),
      ],
    );

final _catalog = ConversationBooks([
  Book.mock().copyWith(id: 1, title: 'Letters', md5: 'abc'),
  Book.mock().copyWith(id: 2, title: 'Letters', md5: 'xyz'),
]);

final _letters = _entry(
  'Folding the letter',
  bookId: 2,
  key: 'md5:abc',
  bookTitle: 'Letters',
  answer: 'Inside the drawer',
);
final _other =
    _entry('Other edition', bookId: 1, key: 'md5:xyz', bookTitle: 'Letters');
final _missing =
    _entry('Missing edition', bookId: 1, key: 'md5:none', bookTitle: 'Letters');
final _general = _entry('General question');

class _History extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _History(List<AiChatHistoryEntry> items) : super(AsyncData(items));

  void _edit(
      String id, AiChatHistoryEntry Function(AiChatHistoryEntry) change) {
    state = AsyncData([
      for (final entry in state.requireValue)
        if (entry.id == id) change(entry) else entry,
    ]);
  }

  @override
  Future<bool> deleteConfirmed(
    List<AiChatHistoryEntry> targets, {
    required String? accountScope,
    required bool ordinary,
    required bool Function(String id) isReplying,
  }) async {
    final ids = targets.map((e) => e.id).toSet();
    state = AsyncData(
        state.requireValue.where((e) => !ids.contains(e.id)).toList());
    return true;
  }

  @override
  Future<bool> setTags(String id, List<String> tags) async {
    _edit(id, (e) => e.copyWith(customTags: normalizeChatTags(tags)));
    return true;
  }

  @override
  Future<bool> setPinned(String id, bool value) async {
    _edit(id, (e) => e.copyWith(pinned: value));
    return true;
  }

  @override
  Future<bool> setArchived(String id, bool value) async {
    _edit(id, (e) => e.copyWith(archived: value));
    return true;
  }

  @override
  Future<void> rename(String id, String? customTitle) async {
    _edit(
        id,
        (e) => e.copyWith(
            customTitle: customTitle,
            clearCustomTitle: customTitle?.isEmpty == true));
  }

  @override
  AiChatHistoryEntry? findById(String id) =>
      state.requireValue.where((e) => e.id == id).firstOrNull;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Chat extends AiChat {
  int calls = 0;
  @override
  Future<bool> generateTitle(AiChatHistoryEntry entry,
      {String? expectedTarget,
      AiProvider? expectedProvider,
      bool automatic = false}) async {
    expect(expectedProvider?.id, 'offline');
    expect(expectedProvider?.model, 'model');
    expect(automatic, isFalse);
    calls++;
    return true;
  }
}

Future<void> _show(
  WidgetTester tester, {
  required List<AiChatHistoryEntry> items,
  int? bookId,
  _Chat? chat,
  List<String>? actions,
}) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [
      aiHistoryProvider.overrideWith((ref) => _History(items)),
      conversationBooksProvider.overrideWith((ref) async => _catalog),
      if (chat != null) aiChatProvider.overrideWith(() => chat),
    ],
    child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          child: ConversationDrawer(
            bookId: bookId,
            bookTitle: bookId == null ? null : 'Letters',
            onNewTopic: () => actions?.add('new'),
            onDeleted: (ids, _) => actions?.add('delete ${ids.join(",")}'),
            onOpen: (e) async => actions?.add('open ${e.id}'),
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _options(WidgetTester tester, AiChatHistoryEntry entry) async {
  await tester.tap(find.byKey(ValueKey('actions-${entry.id}')));
  await tester.pumpAndSettle();
}

void main() {
  test(
      'topic preview and resume use the same edition and respect a blank topic',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final list = [_other, _missing, _letters];
    expect(_catalog.resumeTopic(1, list)?.id, _letters.id);
    await Prefs().prefs.setString(_catalog.resumeKey(1)!, '');
    expect(_catalog.resumeTopic(1, list), isNull);
    expect(_catalog.resumeTopic(2, list)?.id, _other.id);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('book keys outrank local IDs and a book name alone never binds', () {
    expect(_catalog.resolve(_letters)?.id, 1);
    expect(_catalog.resolve(_other)?.id, 2);
    expect(_catalog.resolve(_missing), isNull);
    expect(_catalog.resolve(_entry('old', bookTitle: 'Letters')), isNull);
    expect(_catalog.resolve(_entry('old', bookTitle: 'Letters', bookId: 2))?.id,
        2);
    expect(_catalog.resolve(_entry('old', bookTitle: 'Another', bookId: 2)),
        isNull);
  });

  for (final book in [null, 1]) {
    testWidgets('searches only visible turns in scope $book', (t) async {
      final encoded =
          Uri.encodeComponent(base64.encode(utf8.encode('Torch River')));
      final raw =
          "<think>hiddenidea</think><tool-step name='lookupnovel' args='secretarg' result='rawresult' status='done'/><reply text_b64='$encoded'/>";
      final plain = _entry('plain example',
          key: 'md5:abc', bookId: 1, answer: 'Torch River');
      final rich = _entry('encoded example', key: 'md5:abc', bookId: 1)
          .copyWith(messages: [
        ChatMessage.humanText('Question'),
        ChatMessage.human(ChatMessageContent.image(data: 'imagepayload')),
        ChatMessage.system('privatepolicy'),
        ChatMessage.ai(raw),
      ]);
      await _show(t, items: [plain, rich], bookId: book);
      for (final keyword in [
        'Torch River',
        'Question',
        'lookupnovel',
        'hiddenidea',
        'secretarg',
        'rawresult',
        'privatepolicy',
        'imagepayload',
        encoded
      ]) {
        await t.enterText(find.byType(TextField), keyword);
        await t.pumpAndSettle();
        for (final entry in [plain, rich]) {
          expect(
              find.text(entry.id),
              ['Torch River', 'Question'].contains(keyword)
                  ? findsOneWidget
                  : findsNothing,
              reason: keyword);
        }
      }
    });
  }

  testWidgets(
      'large Markdown replies keep reasoning folded, copy only the answer',
      (tester) async {
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    tester.view.physicalSize = const Size(335, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Prefs().aiChatFontSize = 24;
    final entry = _entry('sample',
        key: 'md5:abc',
        bookId: 1,
        bookTitle: 'Letters',
        answer:
            '<think>internal reasoning</think>\n# Answer\n\n> a quote\n\n```dart\n${'a' * 64}\n```');
    await tester.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider.overrideWith((ref) => _History([entry])),
          conversationBooksProvider.overrideWith((ref) async => _catalog),
        ],
        child: MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: AiChatPage())));
    await tester.pumpAndSettle();
    await _tap(tester, entry.id);
    final l = L10n.of(tester.element(find.byType(AiChatStream)));
    final heading = find.text(l.aiThinkingHint);
    await tester.ensureVisible(heading);
    await tester.pumpAndSettle();
    expect(find.textContaining('internal reasoning', findRichText: true),
        findsNothing);
    expect(find.textContaining('a quote', findRichText: true), findsWidgets);
    await tester.tap(heading);
    await tester.pumpAndSettle();
    expect(find.textContaining('internal reasoning', findRichText: true),
        findsWidgets);
    await tester.tap(heading);
    await tester.pumpAndSettle();
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final copy = find.byTooltip(l.commonCopy).last;
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    AnxToast.fToast.init(tester.element(find.byType(AiChatStream)));
    await tester.tap(copy);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(copied, contains('# Answer'));
    expect(copied, contains('> a quote'));
    expect(copied, isNot(contains('internal reasoning')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings opens any book transcript and starts a clean free chat',
      (tester) async {
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    await tester.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider
              .overrideWith((ref) => _History([_letters, _other, _general])),
          conversationBooksProvider.overrideWith((ref) async => _catalog),
        ],
        child: MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: AiChatPage())));
    await tester.pumpAndSettle();
    for (final item in [_general, _other, _letters]) {
      expect(find.text(item.id), findsOneWidget);
    }
    await _tap(tester, _letters.id);
    final scope =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    expect(scope.read(aiChatProvider.notifier).currentSessionId, _letters.id);
    expect(scope.read(aiChatProvider).requireValue, hasLength(2));
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Remember'), findsNothing);
    final edit = find.byTooltip(
        L10n.of(tester.element(find.byType(AiChatStream))).aiEditAndResend);
    await tester.ensureVisible(edit);
    final question = tester.getRect(find.text('Question'));
    final pencil =
        tester.getRect(find.widgetWithIcon(IconButton, Icons.edit_outlined));
    final bubble = tester.getRect(find.byKey(const ValueKey('user-bubble-0')));
    expect(bubble.width, lessThan(question.width + 40));
    expect(pencil.right, closeTo(bubble.right, 1));
    expect(pencil.top, greaterThanOrEqualTo(bubble.bottom - 3));
    expect(find.text('18:43'), findsOneWidget);
    expect(pencil.top, greaterThanOrEqualTo(question.bottom));
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        'Question');
    expect(scope.read(aiChatProvider).requireValue, hasLength(2));
    expect(scope.read(aiChatProvider.notifier).currentSessionId, _letters.id);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _tap(tester, 'New topic');
    expect(scope.read(aiChatProvider.notifier).currentSessionId, isNull);
    expect(scope.read(aiChatProvider).requireValue, isEmpty);
  });

  testWidgets(
      'old summaries remain in recent chats without reader-only filters',
      (tester) async {
    AiChatHistoryEntry section(String title, int index, String key) =>
        AiChatHistoryEntry.fromJson({
          ..._letters.toJson(),
          'id': title,
          'updatedAt': index,
          'bookKey': key,
          'customTitle': title,
          'summaryNode': 's$index',
          'summaryOrder': index,
        });
    await _show(tester, bookId: 1, items: [
      _letters,
      section('Part Two', 2, 'md5:abc'),
      section('Part One', 1, 'md5:abc'),
      section('Foreign', 0, 'md5:xyz')
    ]);
    expect(find.text('Summaries'), findsNothing);
    expect(find.text('With sources'), findsNothing);
    expect(find.text('Archived'), findsNothing);
    expect(find.text(_letters.id), findsOneWidget);
    expect(find.text('Foreign'), findsNothing);
    expect(find.text('Part One'), findsOneWidget);
    expect(find.text('Part Two'), findsOneWidget);
    await _options(tester, _letters);
    expect(find.text('Archive'), findsNothing);
    expect(find.text('Pin'), findsOneWidget);
  });

  testWidgets(
      'an old chapter answer can be reopened without running its old prompt',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    final entry = AiChatHistoryEntry.fromJson({
      ..._letters.toJson(),
      'id': 'chapter',
      'customTitle': 'Part One',
      'summaryNode': 'previous',
      'summaryOrder': 1,
    });
    expect(entry.toJson(), isNot(contains('summaryNode')));
    expect(entry.toJson(), isNot(contains('summaryOrder')));
    await tester.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider.overrideWith((ref) => _History([entry])),
          conversationBooksProvider.overrideWith((ref) async => _catalog),
        ],
        child: MaterialApp(
          navigatorKey: navigatorKey,
          locale: const Locale('en'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: const AiChatPage(),
        )));
    await tester.pumpAndSettle();
    await _tap(tester, 'Part One');
    final scope =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    expect(scope.read(aiChatProvider).requireValue.last.contentAsString,
        'Inside the drawer');
    expect(scope.read(aiChatProvider.notifier).isReplying, isFalse);
    expect(find.byTooltip('Regenerate'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('group related chats and still open unlinked transcripts',
      (tester) async {
    final actions = <String>[];
    final otherTopic =
        _entry('Second topic', key: 'md5:abc', bookTitle: 'Letters');
    await _show(tester,
        items: [_letters, otherTopic, _general, _missing], actions: actions);
    await _tap(tester, 'By book');
    expect(find.text('General chats'), findsOneWidget);
    expect(find.text('Unlinked books'), findsOneWidget);
    expect(find.text('Letters'), findsOneWidget);
    await _tap(tester, 'Letters');
    expect(find.text(_letters.id), findsOneWidget);
    expect(find.text(otherTopic.id), findsOneWidget);
    await _tap(tester, 'Unlinked books');
    await _tap(tester, _missing.id);
    expect(actions, ['open Missing edition']);
  });

  testWidgets('same-name editions are distinguishable and expand separately',
      (tester) async {
    await _show(tester, items: [_letters, _other]);
    await _tap(tester, 'By book');
    expect(find.text('Letters'), findsNWidgets(2));
    expect(find.textContaining('#2'), findsOneWidget);
    await tester.tap(find.textContaining('#1'));
    await tester.pumpAndSettle();
    expect(find.text(_letters.id), findsOneWidget);
    expect(find.text(_other.id), findsNothing);
  });

  testWidgets('search titles, answers and book names across the entire list',
      (tester) async {
    await _show(tester, items: [_letters, _general]);
    for (final query in ['FoLDiNg', 'Drawer', 'Letters']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
      expect(find.text(_letters.id), findsOneWidget);
      expect(find.text(_general.id), findsNothing);
    }
    await tester.enterText(find.byType(TextField), 'unknown');
    await tester.pumpAndSettle();
    expect(find.text('No matching chats'), findsOneWidget);
  });

  testWidgets('book view only resumes matching topics, or starts a new one',
      (tester) async {
    final actions = <String>[];
    await _show(tester,
        items: [_letters, _general, _other, _missing],
        bookId: 1,
        actions: actions);
    expect(find.text('By book'), findsNothing);
    expect(find.text(_other.id), findsNothing);
    expect(find.text(_missing.id), findsNothing);
    expect(find.text(_general.id), findsNothing);
    await _tap(tester, _letters.id);
    await _tap(tester, 'New topic');
    expect(actions, ['open Folding the letter', 'new']);
  });

  testWidgets('reader searches chapters alongside ordinary conversations',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    final book = _catalog.resolve(_letters)!.copyWith(filePath: 'letters.epub');
    final entry = _letters.copyWith(evidence: {
      1: BookEvidence(scope: 'whole', citations: [
        BookCitation.match(
            1,
            const BookPassage(
                text: 'Inside the drawer',
                chapter: 'Postscript',
                locator: 'L1'),
            'Inside the drawer')
      ]),
    });
    final ordinary =
        _entry('Free chat', bookId: 1, key: 'md5:abc', bookTitle: 'Letters');
    await tester.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider
              .overrideWith((ref) => _History([entry, ordinary, _other])),
          conversationBooksProvider.overrideWith((ref) async => _catalog),
        ],
        child: MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: AiChatStream(
                bookId: 1, bookTitle: book.title, readerBook: book))));
    await tester.pumpAndSettle();
    tester.state<ScaffoldState>(find.byType(Scaffold).last).openDrawer();
    await tester.pumpAndSettle();
    expect(find.text('With sources'), findsNothing);
    expect(find.text('Postscript'), findsOneWidget);
    expect(find.text('Other edition'), findsNothing);
    expect(
        find.descendant(
            of: find.byType(ConversationDrawer),
            matching: find.text('Free chat')),
        findsOneWidget);
    await tester.enterText(
        find.descendant(
            of: find.byType(ConversationDrawer),
            matching: find.byType(TextField)),
        'postscript');
    await tester.pumpAndSettle();
    expect(find.text('Postscript'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(ConversationDrawer),
            matching: find.text('Free chat')),
        findsNothing);
  });

  testWidgets(
      'a synced missing photo blocks edit and retry without replacing the draft',
      (t) async {
    final entry = _general.copyWith(messages: [
      ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text('Explain this picture'),
        ChatMessageContent.text(chatImagePlaceholder),
      ])),
      ChatMessage.ai('Reply'),
    ], attachmentHashes: {
      0: 'a' * 64
    });
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    await t.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([entry])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('en'),
        home: AiChatStream(),
      ),
    ));
    await t.pumpAndSettle();
    final scope =
        ProviderScope.containerOf(t.element(find.byType(AiChatStream)));
    scope.read(aiChatProvider.notifier).loadHistoryEntry(entry);
    await t.pumpAndSettle();
    expect(find.textContaining('Image missing on this device'), findsOneWidget);
    expect(find.textContaining(chatImagePlaceholder), findsNothing);
    await t.enterText(find.byType(TextField), 'Unsent question');
    final l = L10n.of(t.element(find.byType(AiChatStream)));
    for (final action in [l.aiEditAndResend, l.aiRegenerate]) {
      await t.tap(find.byTooltip(action));
      await t.pumpAndSettle();
      expect(find.text('Unsent question'), findsOneWidget);
      expect(scope.read(aiChatProvider).requireValue, entry.messages);
      expect(find.byType(SnackBar), findsOneWidget);
      await t.pump(const Duration(seconds: 5));
      await t.pumpAndSettle();
    }
  });

  testWidgets(
      'only ordinary chats are cleared, pinned and archived are individual actions',
      (t) async {
    final actions = <String>[];
    await _show(t,
        items: [
          _letters.copyWith(pinned: true),
          _general.copyWith(archived: true),
          _other,
        ],
        actions: actions);
    Future<void> open() async {
      await t.tap(find.byTooltip('Show menu').first);
      await t.pumpAndSettle();
      expect(find.text('Delete all chats'), findsNothing);
      await _tap(t, 'Clear ordinary chats');
      expect(find.text('Clear ordinary chats (1)'), findsOneWidget);
      expect(find.textContaining('Older versions may keep'), findsOneWidget);
    }

    await open();
    await _tap(t, 'Cancel');
    expect(actions, isEmpty);
    await open();
    await _tap(t, 'Confirm');
    expect(actions, ['delete ${_other.id}']);
    for (final (label, entry) in [
      ('Pinned', _letters),
      ('Archived', _general)
    ]) {
      await _tap(t, label);
      await _options(t, entry);
      await _tap(t, 'Delete');
      expect(
          find.textContaining('other devices on this account'), findsOneWidget);
      await _tap(t, 'Confirm');
      expect(actions.last, 'delete ${entry.id}');
    }
  });

  testWidgets(
      'ordinary cleanup leaves a pinned draft and background reply intact',
      (t) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    await t.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([
              _letters.copyWith(pinned: true),
              _other,
              _general,
            ])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('en'),
        home: AiChatStream(),
      ),
    ));
    await t.pumpAndSettle();
    final scope =
        ProviderScope.containerOf(t.element(find.byType(AiChatStream)));
    final chat = scope.read(aiChatProvider.notifier);
    final stream = StreamController<List<ChatMessage>>();
    chat.loadHistoryEntry(_other);
    final job = chat.startReply(
        stream.stream, const AiRoute(providerId: 'test', model: 'test'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pumpAndSettle();
    await _tap(t, _letters.id);
    await t.enterText(find.byType(TextField), 'Keep this draft');
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pumpAndSettle();
    await _tap(t, _general.id);
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Show menu').first);
    await t.pumpAndSettle();
    await _tap(t, 'Clear ordinary chats');
    expect(find.text('Clear ordinary chats (1)'), findsOneWidget);
    await _tap(t, 'Confirm');
    expect(chat.currentSessionId, isNull);
    expect(chat.isSessionReplying(_other.id), isTrue);
    expect(scope.read(aiHistoryProvider).requireValue.map((e) => e.id),
        unorderedEquals([_letters.id, _other.id]));
    await _tap(t, _letters.id);
    expect(find.text('Keep this draft'), findsOneWidget);
    stream.add([ChatMessage.ai('Done')]);
    await stream.close();
    await job;
  });

  testWidgets('pin, archive, restore, rename and confirm delete',
      (tester) async {
    final actions = <String>[];
    await _show(tester, items: [_letters, _general], actions: actions);
    await _options(tester, _general);
    await _tap(tester, 'Pin');
    await _tap(tester, 'Pinned');
    expect(find.text(_letters.id), findsNothing);
    await _options(tester, _general);
    await _tap(tester, 'Archive');
    expect(find.text(_general.id), findsNothing);
    await _tap(tester, 'Archived');
    await _options(tester, _general);
    await _tap(tester, 'Unarchive');
    await _tap(tester, 'Recent');
    await _options(tester, _general);
    await _tap(tester, 'Rename Conversation');
    await tester.enterText(find.byType(TextFormField), 'My choice');
    await _tap(tester, 'Save');
    expect(find.text('My choice'), findsOneWidget);
    await _options(tester, _general);
    expect(find.text('Generate title and tags'), findsOneWidget);
    expect(find.text('Copy as Markdown'), findsOneWidget);
    expect(find.text('Save as Markdown'), findsOneWidget);
    await _tap(tester, 'Delete');
    expect(actions, isEmpty);
    await _tap(tester, 'Confirm');
    expect(actions, ['delete General question']);
  });

  testWidgets('title requests require confirmation with the actual destination',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders(const [
      AiProvider(
          id: 'offline',
          title: 'Provider',
          model: 'model',
          url: 'https://site.test/v1',
          protocol: AiProtocol.openai,
          apiKeys: [AiApiKey(id: 'key', key: 'dummy')]),
    ]);
    final chat = _Chat();
    await _show(tester, items: [_general], chat: chat);
    for (final action in ['Cancel', 'Confirm']) {
      await _options(tester, _general);
      await _tap(tester, 'Generate title and tags');
      expect(
          find.textContaining('Provider · model · site.test'), findsOneWidget);
      final l = L10n.of(tester.element(find.byType(AlertDialog)));
      expect(find.textContaining(l.aiTitleExcerpt), findsOneWidget);
      expect(chat.calls, 0);
      await _tap(tester, action);
    }
    expect(chat.calls, 1);
  });

  testWidgets('a disabled title request leads directly to title settings',
      (tester) async {
    await setAiScenarioEnabled(AiScenario.title, false);
    final chat = _Chat();
    await _show(tester, items: [_general], chat: chat);
    await _options(tester, _general);
    await _tap(tester, 'Generate title and tags');
    final l = L10n.of(tester.element(find.byType(AlertDialog)));
    expect(find.textContaining(l.aiSceneOff), findsOneWidget);
    await _tap(tester, l.aiSceneRoutingTitle);
    expect(find.byKey(const ValueKey(AiScenario.title)), findsOneWidget);
    expect(find.byKey(const ValueKey(AiScenario.chat)), findsNothing);
    expect(chat.calls, 0);
  });

  testWidgets('tag groups respect the book and old untagged chats',
      (tester) async {
    final actions = <String>[];
    final topic = _letters.copyWith(generatedTags: ['Poetry', 'Close reading']);
    await _show(tester,
        bookId: 1,
        items: [
          topic,
          _other.copyWith(generatedTags: ['Other book']),
          _entry('Old', key: 'md5:abc'),
          _entry('Hidden', key: 'md5:abc')
              .copyWith(archived: true, customTags: ['Old tag']),
        ],
        actions: actions);
    expect(find.text('#Poetry  #Close reading'), findsOneWidget);
    expect(find.textContaining('offline · model'), findsNothing);
    await _tap(tester, 'Tags');
    expect(find.text('Other book'), findsNothing);
    expect(find.text('Old tag'), findsNothing);
    expect(find.text('Untagged'), findsOneWidget);
    await _tap(tester, 'Poetry');
    await _tap(tester, 'Close reading');
    expect(find.text(topic.id), findsNWidgets(2));
    await tester.tap(find.text(topic.id).last);
    expect(actions, ['open ${topic.id}']);
  });

  testWidgets(
      'details list omitted photos and quote pins, without showing local paths',
      (t) async {
    const quote = ChatCitation('Letter 4', 'Quoted words');
    await ChatPins(_general.id).update({quote.id});
    final entry = _general.copyWith(messages: [
      ChatMessage.humanText(ChatCitation.attach('Question', [quote])),
      ChatMessage.ai('Answer'),
      ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text('Explain this page'),
        ChatMessageContent.image(data: 'anx-img-cache://private.jpg'),
      ])),
      ChatMessage.ai('Answer'),
      ChatMessage.humanText(chatImagePlaceholder),
    ], attachmentHashes: {
      4: 'a' * 64
    });
    await _show(t, items: [entry]);
    await _options(t, entry);
    await _tap(t, 'Chat details');
    expect(find.text('Images excluded from sync by message'), findsOneWidget);
    expect(find.text('#3  Explain this page\n#5'), findsOneWidget);
    expect(find.text('Quotes pinned only on this device'), findsOneWidget);
    expect(find.text('Letter 4'), findsOneWidget);
    expect(find.textContaining('private.jpg'), findsNothing);
    expect(find.textContaining(chatImagePlaceholder), findsNothing);
  });

  testWidgets('global tags can be edited, searched, cleared and inspected',
      (tester) async {
    await _show(tester, items: [_letters, _general]);
    await _options(tester, _letters);
    await _tap(tester, 'Edit tags');
    await tester.enterText(
        find.byType(TextFormField), 'Poetry，#Grammar,poetry');
    await _tap(tester, 'Save');
    expect(find.text('#Poetry  #Grammar'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'gRaMmAr');
    await tester.pumpAndSettle();
    expect(find.text(_general.id), findsNothing);
    await _options(tester, _letters);
    await _tap(tester, 'Chat details');
    expect(find.text('offline · model'), findsOneWidget);
    expect(find.text('Last message'), findsOneWidget);
    expect(find.text('Created'), findsOneWidget);
    await _tap(tester, 'Confirm');
    await _options(tester, _letters);
    await _tap(tester, 'Edit tags');
    await tester.enterText(find.byType(TextFormField), '');
    await _tap(tester, 'Save');
    expect(find.text('No matching chats'), findsOneWidget);
  });

  testWidgets(
      'opening a book resumes its latest unarchived chat by fingerprint',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    final entries = [
      _other.copyWith(updatedAt: 22),
      _entry('Archived', key: 'md5:abc')
          .copyWith(archived: true, updatedAt: 14),
      _entry('Older', key: 'md5:abc').copyWith(pinned: true),
      _letters.copyWith(updatedAt: 5),
    ];
    await tester.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History(entries)),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: const AiChatStream(bookId: 1, bookTitle: 'Letters'),
      ),
    ));
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    expect(
        container.read(aiChatProvider.notifier).currentSessionId, _letters.id);
    expect(container.read(aiChatProvider).requireValue.last.contentAsString,
        'Inside the drawer');
    expect(container.read(aiHistoryProvider).requireValue, entries);

    await tester.enterText(find.byType(TextField), 'Unsent question');
    final history = container.read(aiHistoryProvider.notifier) as _History;
    history._edit(
        _letters.id,
        (entry) => entry.copyWith(
              messages: [
                ...entry.messages,
                ChatMessage.humanText('Where was it sent?'),
                ChatMessage.ai('London'),
              ],
              sentAt: {
                ...entry.sentAt,
                2: DateTime(2026, 1, 1, 19, 12).millisecondsSinceEpoch,
              },
            ));
    await tester.pumpAndSettle();
    expect(find.text('Where was it sent?'), findsOneWidget);
    expect(find.text('19:12'), findsOneWidget);
    expect(find.text('Unsent question'), findsOneWidget);
  });

  testWidgets(
      'resumes the selected topic, including empty, across book reopens',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    final old = _entry('Older', key: 'md5:abc');
    final latest = _letters.copyWith(updatedAt: 50);
    Future<String?> reopen({int book = 1, bool archive = false}) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider.overrideWith((ref) =>
              _History([old.copyWith(archived: archive), latest, _other])),
          conversationBooksProvider.overrideWith((ref) async => _catalog),
        ],
        child: MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: AiChatStream(bookId: book, bookTitle: 'Letters'),
        ),
      ));
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(
              tester.element(find.byType(AiChatStream)))
          .read(aiChatProvider.notifier)
          .currentSessionId;
    }

    expect(await reopen(), latest.id);
    await tester.tap(find.byIcon(Icons.forum_outlined).first);
    await tester.pumpAndSettle();
    await _tap(tester, 'Older');
    expect(await reopen(), old.id);
    expect(await reopen(book: 2), _other.id);
    expect(await reopen(), old.id);
    expect(await reopen(archive: true), latest.id);
    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    expect(await reopen(), isNull);
    expect(await reopen(book: 2), _other.id);
    expect(await reopen(), isNull);
  });

  testWidgets('a narrow reader keeps saved sources without a scope toolbar',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final book = _catalog.resolve(_letters)!.copyWith(filePath: 'letters.epub');
    final entry = _letters.copyWith(evidence: {
      1: BookEvidence(scope: 'read', citations: [
        BookCitation.match(
            1,
            const BookPassage(
                text: 'Inside the drawer',
                chapter: 'First letter',
                locator: 'epubcfi(/6/2!/4/2/1:0)'),
            'Inside the drawer'),
      ]),
    });
    await tester.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([entry])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: AiChatStream(bookId: 1, bookTitle: book.title, readerBook: book),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('[1] First letter'), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-scope')), findsNothing);
    expect(find.text('Before here'), findsNothing);
    expect(
        tester
            .widget<BookEvidenceView>(find.byType(BookEvidenceView))
            .evidence
            .scope,
        'read');
    await tester.tap(find.byTooltip('New topic'));
    await tester.pumpAndSettle();
    expect(find.byType(BookEvidenceView), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'long chats open at the latest turn and keep their own position and draft',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    final long = _letters.copyWith(messages: [
      for (var i = 0; i < 200; i++) ...[
        ChatMessage.humanText('Question $i'),
        ChatMessage.ai('Answer $i'),
      ]
    ]);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([long, _general])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('en'),
        home: AiChatStream(),
      ),
    ));
    await tester.pumpAndSettle();
    await _tap(tester, 'Chats');
    await tester.tap(find.text(long.id));
    await tester.pump();
    await tester.pump();
    expect(find.text('Question 199'), findsOneWidget);
    expect(find.text('Question 0'), findsNothing);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-add-references')));
    await tester.pumpAndSettle();
    await _tap(tester, 'Chats');
    await _tap(tester, 'Question 199\n\nAnswer 199');
    await _tap(tester, 'Confirm · 1');
    final citation = find.descendant(
        of: find.byType(InputChip),
        matching: find.text('Letters · ${long.id}'));
    expect(citation, findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Draft for the long chat');
    await tester.drag(find.byType(ListView), const Offset(0, 620));
    await tester.pumpAndSettle();
    double offset() =>
        tester.widget<ListView>(find.byType(ListView)).controller!.offset;
    final previous = offset();
    expect(previous, greaterThan(180));
    await tester.tap(find.byIcon(Icons.forum_outlined).first);
    await tester.pumpAndSettle();
    await _tap(tester, _general.id);
    expect(find.text('Draft for the long chat'), findsNothing);
    expect(citation, findsNothing);
    await tester.tap(find.byIcon(Icons.forum_outlined).first);
    await tester.pumpAndSettle();
    await _tap(tester, long.id);
    expect(find.text('Draft for the long chat'), findsOneWidget);
    expect(citation, findsOneWidget);
    expect(offset(), closeTo(previous, 1));
    await tester.tap(find.byIcon(Icons.arrow_downward));
    await tester.pumpAndSettle();
    expect(find.text('Question 199'), findsOneWidget);

    // Two selections within the same frame. Even if the first one has
    // attachments to resolve, closing the drawer cannot wait for that I/O.
    final scope =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    final history = scope.read(aiHistoryProvider.notifier) as _History;
    history._edit(
        _general.id,
        (entry) => entry.copyWith(messages: [
              ChatMessage.human(ChatMessageContent.image(data: 'AA==')),
              ChatMessage.ai('A photo'),
            ]));
    await tester.tap(find.byIcon(Icons.forum_outlined).first);
    await tester.pumpAndSettle();
    final drawer =
        tester.widget<ConversationDrawer>(find.byType(ConversationDrawer));
    final pending = drawer.onOpen(history.findById(_general.id)!);
    expect(
        tester.state<ScaffoldState>(find.byType(Scaffold).first).isDrawerOpen,
        isFalse);
    await drawer.onOpen(long);
    await pending;
    await tester.pumpAndSettle();
    expect(scope.read(aiChatProvider.notifier).currentSessionId, long.id);
    expect(find.text('Draft for the long chat'), findsOneWidget);
  });

  testWidgets(
      'the reading panel keeps earlier Markdown stable across keyboard, drawer and streaming frames',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    final entry = _letters.copyWith(messages: [
      for (var i = 0; i < 200; i++) ...[
        ChatMessage.humanText('Question $i'),
        ChatMessage.ai('**Answer $i**'),
      ]
    ]);
    await tester.binding.setSurfaceSize(const Size(430, 920));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([entry, _general])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Builder(
            builder: (context) => Material(
                  child: TextButton(
                    onPressed: () => showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      useSafeArea: true,
                      enableDrag: false,
                      builder: (_) => const ReaderPanel(
                          initial: .62,
                          avoidKeyboard: false,
                          child: AiChatStream(bookId: 1, bookTitle: 'Letters')),
                    ),
                    child: const Text('Open chat'),
                  ),
                )),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open chat'));
    await tester.pumpAndSettle();
    final scope =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    final chat = scope.read(aiChatProvider.notifier);
    final previous = debugOnRebuildDirtyWidget;
    var earlier = 0;
    var shell = 0;
    final seen = find.byWidgetPredicate(
        (w) => w is StyledMarkdown && w.data.contains('Answer 199'));
    expect(seen, findsOneWidget);
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    debugOnRebuildDirtyWidget = (element, built) {
      previous?.call(element, built);
      if (element.widget case StyledMarkdown(:final data)
          when data.contains('Answer 199')) {
        earlier++;
      }
      if (element.widget is AiChatStream) shell++;
    };
    addTearDown(tester.view.resetViewInsets);
    for (final inset in [40, 80, 120, 160, 120, 80, 40, 0]) {
      tester.view.viewInsets =
          FakeViewPadding(bottom: inset * tester.view.devicePixelRatio);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.forum_outlined).first);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(418, 350));
    await tester.pumpAndSettle();
    final panelBuilds = earlier;
    final updates = StreamController<List<ChatMessage>>();
    final reply = chat.startReply(
        updates.stream, AiRoute(providerId: 'offline', model: 'model'));
    void emit(int i) => updates.add([
          ...entry.messages,
          ChatMessage.humanText('Continue'),
          ChatMessage.ai('Part $i'),
        ]);
    emit(0);
    await tester.pump();
    await tester.pump();
    expect(seen, findsOneWidget);
    earlier = shell = 0;
    for (var i = 1; i <= 12; i++) {
      emit(i);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump();
    expect(find.text('Part 12', findRichText: true), findsOneWidget);
    final streamBuilds = earlier;
    final shellBuilds = shell;
    await updates.close();
    await reply;
    await tester.pumpAndSettle();
    debugPrint(
        'Earlier reply builds: panel $panelBuilds, stream $streamBuilds. Chat window builds while streaming: $shellBuilds');
    expect(streamBuilds, 0);
    expect(shellBuilds, 0);
    expect(panelBuilds, 0);
  });

  testWidgets('open a saved chat from the toolbar, then start a new topic',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() => testDocumentsPathOverride = null);
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History([_letters])),
        conversationBooksProvider.overrideWith((ref) async => _catalog),
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: const AiChatStream(),
      ),
    ));
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
    final chat = container.read(aiChatProvider.notifier);
    await _tap(tester, 'Chats');
    await _tap(tester, _letters.id);
    expect(chat.currentSessionId, _letters.id);
    expect(find.byType(ConversationDrawer), findsNothing);
    expect(find.text(_letters.id), findsOneWidget);
    await tester.tap(find.byTooltip('New topic'));
    await tester.pumpAndSettle();
    expect(chat.currentSessionId, isNull);
    expect(container.read(aiChatProvider).requireValue, isEmpty);
    expect(container.read(aiHistoryProvider).requireValue, [_letters]);
  });
}
