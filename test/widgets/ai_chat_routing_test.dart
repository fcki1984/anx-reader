import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/chat_turn.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:flutter/services.dart';
import 'dart:convert';
import 'package:anx_reader/service/ai/chat_image_target.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/models/book.dart';
import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _first = AiProvider(
  id: 'alpha',
  title: 'Alpha',
  url: 'https://example.invalid',
  protocol: AiProtocol.openai,
  apiKeys: [AiApiKey(id: 'a', key: 'dummy')],
  model: 'text',
);
const _second = AiProvider(
  id: 'beta',
  title: 'Beta',
  url: 'https://example.invalid',
  protocol: AiProtocol.openai,
  apiKeys: [AiApiKey(id: 'b', key: 'dummy')],
  model: 'text',
  models: ['text', 'other'],
);

class _RecordingChat extends AiChat {
  final requests = <({AiScenario scenario, AiRoute route})>[];
  final finish = Completer<void>();
  final messages = <String>[];
  final turns = <ChatTurnSelection?>[];
  bool rejectImage = false;
  bool rejectLength = false;

  @override
  Stream<List<ChatMessage>> sendMessageStream(
    String message,
    WidgetRef widgetRef,
    bool isRegenerate, {
    required AiScenario scenario,
    required AiRoute route,
    int? sourceQuestion,
    bool allowCompaction = false,
    Book? memoryBook,
    Set<String> selectedMemories = const {},
    ChatTurnSelection? turnSelection,
    Uint8List? imageBytes,
    int? bookId,
    String? bookTitle,
  }) async* {
    requests.add((scenario: scenario, route: route));
    messages.add(message);
    turns.add(turnSelection);
    if (rejectImage && imageBytes != null) throw StateError('image rejected');
    if (rejectLength) throw const AiContextTooLong(AiContextPart.input, 900);
    yield [ChatMessage.humanText(message), ChatMessage.ai('## AI answer')];
    await finish.future;
  }
}

Future<ProviderContainer> _showChat(
  WidgetTester tester, {
  _RecordingChat? chat,
  Uint8List? image,
}) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [if (chat != null) aiChatProvider.overrideWith(() => chat)],
    child: MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Builder(
        builder: (context) => AiChatStream(initialImageBytes: image),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(tester.element(find.byType(AiChatStream)));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    Prefs().selectedAiService = _first.id;
    Prefs().saveAiProviders([
      _first,
      _second,
      _first.copyWith(id: 'inactive', title: 'Inactive', enabled: false),
    ]);
  });

  testWidgets(
      'a quick result stays an optional attachment, without injecting previous turns',
      (t) async {
    final chat = _RecordingChat();
    await _showChat(t, chat: chat);
    const quote = AiReadingQuoteContext(
        selectedText: 'the original', quickResult: 'Translation · the result');
    t
        .state<AiChatStreamState>(find.byType(AiChatStream))
        .setQuoteContext(quote);
    await t.pumpAndSettle();
    expect(chat.messages, isEmpty);
    expect(find.text('the original'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('remove-selected-text')));
    await t.pumpAndSettle();
    expect(find.text('the original'), findsNothing);
    expect(find.text('Translation · the result'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'How?');
    await t.pump();
    await t.tap(find.byIcon(Icons.send));
    await t.pump();
    chat.finish.complete();
    await t.pumpAndSettle();
    expect(chat.messages, ['> Translation · the result\n\nHow?']);
    expect(quote.copyWith(clearResult: true).buildPromptEnvelope('Why?'),
        '> the original\n\nWhy?');
  });

  testWidgets('a temporary model never changes service defaults',
      (tester) async {
    final container = await _showChat(tester);
    final chat = container.read(aiChatProvider.notifier);
    final defaults = Prefs().getAiProviders();
    expect(find.text('Alpha · text'), findsOneWidget);
    await tester.tap(find.byTooltip('Model for this conversation'));
    await tester.pumpAndSettle();
    expect(find.text('Inactive · text'), findsNothing);
    expect(find.text('Beta · text'), findsOneWidget);
    await tester.tap(find.text('other'));
    await tester.pumpAndSettle();
    expect(chat.sessionRoute?.providerId, 'beta');
    expect(chat.sessionRoute?.model, 'other');
    expect(find.text('other'), findsOneWidget);
    expect(Prefs().selectedAiService, 'alpha');
    expect(Prefs().getAiProviders(), defaults);

    await tester.tap(find.byTooltip('Model for this conversation'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Follow default'));
    await tester.pumpAndSettle();
    expect(chat.sessionRoute, isNull);
    expect(find.text('Alpha · text'), findsOneWidget);

    chat.selectSessionRoute(AiRoute(providerId: 'beta', model: 'other'));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    expect(chat.sessionRoute, isNull);
    expect(find.text('Alpha · text'), findsOneWidget);
  });

  for (final enterSends in [false, true]) {
    testWidgets('chat edits multiline Markdown, enterSends=$enterSends',
        (tester) async {
      if (enterSends) Prefs().enterSendsMessage = true;
      final chat = _RecordingChat();
      await _showChat(tester, chat: chat);
      final field = find.byType(TextField);
      final input = tester.widget<TextField>(field);
      expect(input.textInputAction,
          enterSends ? TextInputAction.send : TextInputAction.newline);
      await tester.enterText(field, '# 标题');
      await tester.pump();
      if (enterSends) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (enterSends) {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.pump();
      expect(chat.messages, isEmpty);
      expect(input.controller!.text, '# 标题\n');
      await tester.enterText(field, '标题\n第二行');
      await tester.pump();
      if (!enterSends) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (!enterSends) {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.pump();
      chat.finish.complete();
      await tester.pumpAndSettle();
      expect(chat.messages, ['# 标题\n第二行']);
      expect(input.controller!.text, isEmpty);
    });
  }

  testWidgets('two messages keep the current heading and the next plain draft',
      (tester) async {
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    final field = find.byType(TextField);
    final controller = tester.widget<TextField>(field).controller!;
    await tester.enterText(field, '# A');
    await tester.pump();
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    const composing = TextEditingValue(
      text: 'A',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 1),
    );
    tester.testTextInput.updateEditingValue(composing);
    await tester.pump();
    expect(controller.value.text, '# A');
    expect(controller.selection.extentOffset, 3);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(chat.messages, ['# A']);
    expect(controller.text, isEmpty);

    // This A arrives on the same connection while the first reply is active.
    tester.testTextInput.updateEditingValue(composing);
    await tester.pump();
    expect(controller.text, 'A');
    expect(controller.value.composing, composing.composing);
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(controller.text, 'A');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(chat.messages, ['# A', 'A']);
    expect(controller.text, isEmpty);
  });

  testWidgets('switching Markdown display sends the original message',
      (tester) async {
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    const message = '# 对照\n- **第一条**\n> 引文';
    await tester.enterText(find.byType(TextField), message);
    await tester.pump();
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(find.byTooltip('Show Markdown formatting'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.messages, [message]);
  });

  for (final source in [false, true]) {
    testWidgets('user and assistant always render headings, source=$source',
        (tester) async {
      final chat = _RecordingChat();
      await _showChat(tester, chat: chat);
      final input =
          tester.widget<TextField>(find.byType(TextField)).controller!;
      await tester.enterText(find.byType(TextField), '# A');
      await tester.pump();
      expect(input.value.text, 'A');
      if (source) {
        await tester.tap(find.byTooltip('Show Markdown source'));
        await tester.pump();
        expect(input.value.text, '# A');
      }
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      chat.finish.complete();
      await tester.pumpAndSettle();
      expect(chat.messages, ['# A']);
      final visible = tester
          .widgetList<RichText>(find.descendant(
              of: find.byType(StyledMarkdown), matching: find.byType(RichText)))
          .map((r) => r.text.toPlainText(includePlaceholders: false).trim());
      expect(visible, containsAll(['A', 'AI answer']));
      expect(visible, isNot(contains('# A')));
    });
  }

  test(
      'image destination consent stays on the device and follows the exact model and endpoint',
      () async {
    expect(const ChatImageTarget(_first).needsConsent, isFalse);
    await Prefs().prefs.setString(
        'aiRoute_vision', jsonEncode({'providerId': 'beta', 'model': 'other'}));
    expect(const ChatImageTarget(_first).needsConsent, isTrue);
    final target = ChatImageTarget(_second.copyWith(model: 'other'));
    expect(target.needsConsent, isFalse);
    await Prefs().prefs.setBool('localChatScene.vision', false);
    expect(target.needsConsent, isTrue);
    await target.allow();
    expect(target.needsConsent, isFalse);
    expect(const ChatImageTarget(_second).needsConsent, isTrue);
    expect(
        ChatImageTarget(
                _second.copyWith(model: 'other', url: 'https://second.invalid'))
            .needsConsent,
        isTrue);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('imageConsent')));
    expect(ChatImageTarget(_first.copyWith(model: 'gpt-3.5-turbo')).textOnly,
        isTrue);
    expect(ChatImageTarget(_first.copyWith(model: 'gpt-4o')).textOnly, isFalse);
  });

  testWidgets(
      'cancel and rejection keep both the attachment and the Markdown draft',
      (tester) async {
    await Prefs().prefs.setBool('localChatScene.vision', false);
    final chat = _RecordingChat()..rejectImage = true;
    final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    await _showChat(tester, chat: chat, image: image);
    await tester.enterText(find.byType(TextField), '# Photo');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(find.text('Send this image to the chat model?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(chat.messages, isEmpty);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(chat.messages, ['# Photo']);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '# Photo');
    expect(find.byType(Image), findsWidgets);
    expect(find.textContaining('Image request failed'), findsOneWidget);
  });

  testWidgets(
      'a window error identifies the largest part and restores the editable draft',
      (tester) async {
    final chat = _RecordingChat()..rejectLength = true;
    await _showChat(tester, chat: chat);
    const draft = 'A long question to shorten';
    await tester.enterText(find.byType(TextField), draft);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(
        find.textContaining(
            'Your current input uses the most space, about 900 tokens.'),
        findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        draft);
    chat.rejectLength = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Short');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.messages, [draft, 'Short']);
  });

  testWidgets(
      'regeneration resends the original question and leaves a new draft alone',
      (tester) async {
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    chat.restore([ChatMessage.humanText('# Earlier'), ChatMessage.ai('A')],
        sessionId: 'saved');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '# My next question');
    await tester.pumpAndSettle();
    final button = find.byTooltip('Regenerate');
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.messages, ['# Earlier']);
    expect(chat.currentSessionId, 'saved');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '# My next question');
  });

  testWidgets('a missing model blocks sending and leaves the draft intact',
      (tester) async {
    final chat = _RecordingChat();
    final container = await _showChat(tester, chat: chat);
    chat.selectSessionRoute(AiRoute(providerId: 'beta', model: 'other'));
    container.read(aiProvidersProvider.notifier).updateProvider(
          _second.copyWith(models: []),
        );
    await tester.pump();
    expect(find.text('other · Model unavailable'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'private draft');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TextField>(find.byType(TextField, skipOffstage: false))
            .controller!
            .text,
        'private draft');
    expect(find.textContaining('Choose another model'), findsOneWidget);
    expect(chat.requests, isEmpty);
  });

  testWidgets(
      'the single Markdown switch preserves source, role stays in this topic',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final chat = (await _showChat(tester)).read(aiChatProvider.notifier);
    final original = CompanionCatalog.roleInstruction;
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Role for this chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Feynman Tutor'));
    await tester.pumpAndSettle();
    final selected = SessionRole(chat.currentSessionId);
    expect(selected.instruction, AiReadingPersona.feynman.systemInstruction);
    expect(CompanionCatalog.roleInstruction, original);
    const draft = '**Two claims**';
    await tester.enterText(find.byType(TextField), draft);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Preview Markdown'), findsNothing);
    final input = tester.widget<TextField>(find.byType(TextField)).controller!;
    expect(input.value.text, 'Two claims');
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(input.value.text, draft);
    await tester.tap(find.byTooltip('Show Markdown formatting'));
    await tester.pump();
    expect(input.value.text, 'Two claims');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        draft);
    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    expect(SessionRole(chat.currentSessionId).instruction, original);
    expect(selected.instruction, AiReadingPersona.feynman.systemInstruction);
    expect(tester.takeException(), isNull);
  });

  testWidgets('web and tool switches stay with one conversation on a phone',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await const TavilySettings(enabled: true, url: 'https://example.org')
        .save();
    Prefs().enabledAiToolIds = ['calculator'];
    final container = await _showChat(tester);
    final chat = container.read(aiChatProvider.notifier);
    expect(find.text('Try a quick prompt'), findsNothing);
    final web = find.byKey(const ValueKey('chat-web-search'));
    expect(tester.widget<IconButton>(web).isSelected, false);
    await tester.tap(web);
    await tester.pumpAndSettle();
    final selected = SessionTools(chat.currentSessionId);
    expect(selected.web, isTrue);
    expect(tester.widget<IconButton>(web).isSelected, true);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Try a quick prompt'), findsNothing);
    await tester.tap(find.text('AI Tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-all-tools')));
    await tester.pumpAndSettle();
    expect(selected.allOff, isTrue);
    expect(Prefs().enabledAiToolIds, ['calculator']);
    await tester.tap(find.text('Use global tool settings'));
    await tester.pumpAndSettle();
    expect(selected.allOff, isTrue);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(FilledButton)));
    await tester.pumpAndSettle();
    expect(selected.followsGlobal, isTrue);
    expect(selected.web, isTrue);
    expect(selected.enabled, ['calculator']);
    expect(find.text('Use global tool settings'), findsNothing);
    Navigator.pop(tester.element(find.byType(SimpleDialog)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(web).isSelected, false);
    expect(SessionTools(chat.currentSessionId).enabled, ['calculator']);
    expect(TavilySettings.load().available, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first message already shows the available book lookup scope',
      (tester) async {
    Prefs().enabledAiToolIds = ['book_content_search'];
    await SearchAgent.book
        .select(const AiRoute(providerId: 'alpha', model: 'text'));
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    await tester.tap(find.byKey(const ValueKey('chat-turn-scope')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('turn-tool-book_content_search')),
        findsOneWidget);
    expect(chat.requests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a bookless chat limits skills and excludes memories or notes for just one turn',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await const PersonalMemory(
            '1', 'A remembered preference', ['apple'], true, null)
        .save();
    Prefs().enabledAiToolIds = ['notes_search', 'reading_history'];
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    Future<void> tap(Finder item) async {
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    Finder keyed(String name) => find.byKey(ValueKey(name));
    await tap(find.byIcon(Icons.more_vert));
    await tap(find.text('AI Tools'));
    await tap(keyed('chat-skill-candidates'));
    await tap(find.text('None'));
    await tap(keyed('chat-skill-critique'));
    await tap(find.text('Confirm'));
    final session = SessionTools(chat.currentSessionId);
    expect(session.skillIds, {'critique'});
    Navigator.pop(tester.element(find.byType(SimpleDialog)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'apple');
    await tester.pumpAndSettle();
    await tap(keyed('chat-turn-scope'));
    expect(find.text('A remembered preference'), findsOneWidget);
    await tap(keyed('turn-memory-1'));
    await tap(keyed('turn-tool-notes_search'));
    await tap(keyed('turn-skills'));
    expect(keyed('chat-skill-critique'), findsOneWidget);
    expect(keyed('chat-skill-terms'), findsNothing);
    await tap(keyed('chat-skill-critique'));
    await tap(find.text('Confirm').last);
    await tap(find.text('Confirm'));
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.turns.single?.memoryIds, isEmpty);
    expect(chat.turns.single?.skillIds, isEmpty);
    expect(chat.turns.single?.sources, {'reading_history'});
    expect(session.skillIds, {'critique'});
    expect(PersonalMemory.find('1')?.enabled, isTrue);
    await tester.enterText(find.byType(TextField), 'apple again');
    await tap(find.byIcon(Icons.send));
    expect(chat.turns.last, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'missing web agent blocks a first message locally and lets the reader turn off web',
      (tester) async {
    await const TavilySettings(enabled: true, url: 'https://example.invalid')
        .save();
    final chat = _RecordingChat();
    await _showChat(tester, chat: chat);
    await tester.tap(find.byKey(const ValueKey('chat-web-search')));
    await tester.enterText(find.byType(TextField), 'Do not lose this draft');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(chat.requests, isEmpty);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'Do not lose this draft');
    expect(
        find.byKey(const ValueKey('chat-web-permission-hint')), findsOneWidget);
    await tester.tap(find.byType(SnackBarAction));
    await tester.pumpAndSettle();
    expect(SessionTools(chat.currentSessionId).web, isFalse);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.messages, ['Do not lose this draft']);
  });

  testWidgets(
      'a pinned model with the same name and a moved endpoint needs reselection',
      (tester) async {
    final chat = _RecordingChat();
    final container = await _showChat(tester, chat: chat);
    chat.selectSessionRoute(const AiRoute(providerId: 'alpha', model: 'text'));
    container
        .read(aiProvidersProvider.notifier)
        .updateProvider(_first.copyWith(url: 'https://moved.invalid'));
    await tester.pumpAndSettle();
    expect(find.text('text · Model unavailable'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Private');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(find.textContaining('address or protocol changed'), findsOneWidget);
    expect(chat.requests, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Model for this conversation'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('Alpha · text')));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    chat.finish.complete();
    await tester.pumpAndSettle();
    expect(chat.messages, ['Private']);
  });

  test('editing keeps the session choice, opening another chat resets it',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier);
    chat.restore([], sessionId: 'first');
    chat.selectSessionRoute(AiRoute(providerId: 'beta', model: 'other'));
    chat.restore([ChatMessage.human(ChatMessageContent.image(data: 'AA=='))]);
    expect(chat.sessionRoute?.model, 'other');
    chat.restore([], sessionId: 'second');
    expect(chat.sessionRoute, isNull);
  });
}
