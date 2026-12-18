import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });
  test('book lookup guidance follows the current book and session permissions',
      () async {
    String system(int? bookId, [String? question]) => LangchainAiRegistry(null,
            sessionId: 'one',
            readerQuery: question,
            sources: bookId == null ? null : ChatBookSources(bookId))
        .buildAgentSystemMessageForTest(isReading: true)
        .contentAsString;
    const search = 'book_content_search';
    expect(system(null), isNot(contains(search)));
    expect(system(1), isNot(contains(search)));
    Prefs().saveAiProviders([
      const AiProvider(
          id: 'one',
          title: 'Fixture',
          protocol: AiProtocol.responses,
          model: 'child',
          url: 'https://example.invalid',
          apiKeys: [AiApiKey(id: 'local', key: 'fake')])
    ]);
    await SearchAgent.book
        .select(const AiRoute(providerId: 'one', model: 'child'));
    expect(system(1), contains(search));
    const titles = 'current_book_toc';
    const titleQuestion = '这本书第二章叫什么？';
    expect(system(1, titleQuestion), contains(titles));
    expect(system(1, titleQuestion),
        isNot(contains('delegate verification to $search')));
    expect(system(1, '第二章为什么要改渡船规定？'),
        contains('delegate verification to $search'));
    expect(system(1, '例外呢？'), isNot(contains(titles)));
    await SessionTools('one').setEnabled(titles, false);
    expect(system(1, titleQuestion), isNot(contains(titles)));
    expect(system(1), contains('notes_search'));
    await SessionTools('one').setEnabled('notes_search', false);
    expect(system(1), isNot(contains('notes_search')));
    await SessionTools('one').setEnabled(search, false);
    expect(system(1), isNot(contains(search)));
    await SessionTools('one').followGlobal();
    expect(system(1), contains(search));
    Prefs().enabledAiToolIds = ['calculator'];
    expect(system(1), isNot(contains(search)));
  });
  test('legacy restrictions survive retirement of dedicated generation tools',
      () async {
    final session = SessionTools('one');
    for (final id in ['current_notes_digest', 'mindmap_draw', 'study_cards']) {
      expect(AiToolRegistry.byId(id), isNull);
      expect(AiToolRegistry.sanitizeIds([id]), isEmpty);
    }
    expect(session.allowNotesDigest, isTrue);
    await Prefs()
        .prefs
        .setStringList('localChatTools.one', ['current_notes_digest']);
    expect(session.allowNotesDigest, isFalse);
    expect(session.enabled, contains('notes_search'));
    await session.setEnabled('notes_search', false);
    await session.setEnabled('notes_search', true);
    expect(session.allowNotesDigest, isTrue);
    await Prefs().prefs.setStringList('enabledAiTools', ['notes_search']);
    expect(session.allowNotesDigest, isFalse);
    Prefs().enabledAiToolIds = ['notes_search', 'calculator'];
    expect(session.allowNotesDigest, isFalse);
    Prefs().enabledAiToolIds = ['calculator'];
    Prefs().enabledAiToolIds = ['calculator', 'notes_search'];
    expect(session.allowNotesDigest, isTrue);
    await Prefs()
        .prefs
        .setStringList('enabledAiTools', ['current_notes_digest']);
    expect(session.enabled, isEmpty);
    expect(session.allowNotesDigest, isFalse);
  });
  test(
      'conversation overrides cannot grant disabled permissions or change global settings',
      () async {
    final a = SessionTools('one');
    final b = SessionTools('two');
    Prefs().enabledAiToolIds = ['current_time', 'calculator'];
    expect(AiToolRegistry.byId('saved_prompt'), isNull);
    expect(() => a.setEnabled('personal_memory', true), throwsArgumentError);
    await a.setEnabled('calculator', false);
    expect(SessionTools('one').enabled, ['current_time']);
    expect(b.enabled, ['current_time', 'calculator']);
    await a.setAllOff(true);
    expect(a.enabled, isEmpty);
    await a.setAllOff(false);
    expect(a.enabled, ['current_time']);
    await a.clear();
    expect(a.enabled, b.enabled);
    expect(Prefs().enabledAiToolIds, ['current_time', 'calculator']);
  });
  test('web is local to this chat and requires a configured device', () async {
    final a = SessionTools('one');
    await a.setWeb(true);
    expect(a.web, isFalse);
    await const TavilySettings(enabled: true, url: 'https://example.net')
        .save();
    expect(a.web, isFalse);
    await a.setWeb(true);
    expect(SessionTools('one').web, isTrue);
    expect(SessionTools('two').web, isFalse);
    await SessionTools.clearAll();
    expect(a.web, isFalse);
    expect(TavilySettings.load().available, isTrue);
  });

  test('restoring global tools clears chat restrictions but preserves web',
      () async {
    await const TavilySettings(enabled: true, url: 'https://example.org')
        .save();
    Prefs().enabledAiToolIds = ['calculator'];
    for (final web in [true, false]) {
      final chat = SessionTools('chat-$web');
      await chat.setWeb(web);
      expect(chat.followsGlobal, isTrue);
      await chat.setEnabled('calculator', false);
      await chat.setAllOff(true);
      expect(chat.followsGlobal, isFalse);
      await chat.followGlobal();
      expect(chat.followsGlobal, isTrue);
      expect(chat.web, web);
      expect(chat.enabled, ['calculator']);
      Prefs().enabledAiToolIds = ['calculator', 'cleanup_rule'];
      expect(chat.enabled, ['calculator', 'cleanup_rule']);
      Prefs().enabledAiToolIds = ['calculator'];
    }
  });
}
