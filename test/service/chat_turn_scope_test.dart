import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_turn.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/search/delegated_search_tool.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/tools/personal_memory_tool.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test(
      'local background and search choices need confirmation after a destination change',
      () async {
    final service = AiProvider(
        id: 'one',
        title: 'Local',
        model: 'same',
        url: 'https://one.invalid/v1',
        protocol: AiProtocol.openai,
        apiKeys: const [AiApiKey(id: 'a', key: 'dummy')]);
    Prefs().saveAiProviders([service]);
    const route = AiRoute(providerId: 'one', model: 'same');
    final choice = route.bind([service]);
    final entry = AiChatHistoryEntry(
        id: 'test',
        serviceId: service.id,
        model: route.model,
        modelChoice: (explicit: true, endpoint: choice.endpoint),
        messages: const [],
        createdAt: 1,
        updatedAt: 1,
        completed: true);
    await setAiRoute(AiScenario.inline, choice);
    expect(
        jsonDecode(Prefs().prefs.getString('aiRoute_inline')!), route.toJson());
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains(choice.endpoint)));
    await const CompactionOptions(route: route).save();
    expect(CompactionOptions.read().model(null)?.url, service.url);
    expect(resolveAiProvider([service], AiScenario.inline)?.url, service.url);
    expect(ConversationTitle.target(entry)?.url, service.url);
    await SearchAgent.web.select(route);
    await MemoryBackground.configure(route, enabled: true);
    await const TavilySettings(enabled: true, url: 'https://search.invalid')
        .save();
    final session = SessionTools('chat');
    await session.setWeb(true);
    final queued =
        ChatTurnScope.capture(session, message: 'Search for this term');
    expect(queued.canSearch(session, SearchAgent.web), isTrue);
    await const TavilySettings(enabled: true, url: 'https://changed.invalid')
        .save();
    expect(queued.canSearch(session, SearchAgent.web), isFalse);
    expect(SearchAgent.web.provider?.url, service.url);
    expect(MemoryBackground.target?.url, service.url);
    final moved = service.copyWith(url: 'https://two.invalid/v1');
    Prefs().saveAiProviders([moved]);
    expect(SearchAgent.web.provider, isNull);
    expect(CompactionOptions.read().model(null), isNull);
    expect(ConversationTitle.target(entry), isNull);
    expect(resolveAiProvider([moved], AiScenario.inline), isNull);
    await setAiRoute(AiScenario.inline, route.bind([moved]));
    expect(resolveAiProvider([moved], AiScenario.inline)?.url, moved.url);
    await setAiRoute(AiScenario.inline, null);
    expect(getAiRoute(AiScenario.inline), isNull);
    expect(MemoryBackground.target, isNull);
    await SearchAgent.web.select(route);
    await MemoryBackground.configure(route, enabled: false);
    expect(SearchAgent.web.provider?.url, moved.url);
    expect(MemoryBackground.target?.url, moved.url);
    expect(MemoryBackground.enabled, isFalse);
  });

  test('bookless skills intersect the current catalog, this chat and this turn',
      () async {
    const draft = (name: 'Find examples', body: 'Private procedure');
    await CompanionCatalog.save(skill: true, draft: draft);
    final custom = CompanionCatalog.items(skill: true).single;
    final session = SessionTools('one');
    await session.setSkillIds({'critique', 'terms'});
    final turn = ChatTurnScope.capture(session,
        message: 'Find an objection',
        selection: (
          skillIds: {'critique', custom.id},
          memoryIds: null,
          sources: null
        ));
    expect(turn.skills.keys, ['critique']);
    expect(LoadReadingSkill.candidates(SessionTools('two')).keys,
        contains(custom.id));
    expect(LoadReadingSkill.candidates(session).keys,
        unorderedEquals(['critique', 'terms']));
    final tool = LoadReadingSkill(sessionId: session.id, offered: turn.skills);
    expect(tool.description, isNot(contains(custom.name)));
    expect(tool.inputJsonSchema['properties']['skill']['enum'], ['critique']);
    expect(() => tool.run({'skill': 'terms'}), throwsFormatException);
    expect(tool.run({'skill': 'critique'})['method'], isNotEmpty);
    await session.setSkillIds({'terms'});
    expect(() => tool.run({'skill': 'critique'}), throwsStateError);
    await session.setSkillIds({});
    expect(LoadReadingSkill(sessionId: session.id).available, isFalse);
    await session.followGlobal();
    expect(session.skillIds, isNull);
    expect(LoadReadingSkill.candidates(session).keys, contains(custom.id));
    await session.setAllOff(true);
    expect(LoadReadingSkill.candidates(session), isEmpty);
    await session.clear();
    expect(session.followsGlobal, isTrue);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('@skill.')));
  });

  test(
      'a synced edit needs local consent, an unchanged replay keeps the prior choice',
      () async {
    const data = ReadingDataStore();
    const item =
        PersonalMemory('1', 'Keep it brief', ['apple'], true, 'original');
    await item.save();
    final turn = ChatTurnScope.capture(SessionTools('one'), message: 'apple');
    expect(turn.memories.single.text, 'Keep it brief');
    Future<void> apply(String text, List<String> tags) => data.apply(
        ReadingData.memories,
        {
          '1': jsonEncode({'text': text, 'tags': tags})
        },
        () {});
    await apply(item.text, item.tags);
    expect(PersonalMemory.find('1')!.enabled, isTrue);
    await apply(item.text, []);
    expect(PersonalMemory.find('1')!.enabled, isFalse);
    expect(turn.memories, isEmpty);
    await PersonalMemory.find('1')!.copyWith(enabled: true).save();
    await apply('Changed remotely', []);
    expect(PersonalMemory.find('1')!.enabled, isFalse);
    expect(PersonalMemory.find('1')!.source, 'original');
    await data.apply(
        ReadingData.memories,
        {
          '2': jsonEncode({'text': 'New', 'tags': []})
        },
        () {});
    expect(PersonalMemory.relevant('apple', null), isEmpty);
    final memoryTool = PersonalMemoryTool(
        () => throw StateError('unexpected prompt'),
        allowedIds: {},
        authorized: () => true);
    await expectLater(
        memoryTool.run({
          'action': 'delete',
          'ids': ['1']
        }),
        throwsArgumentError);
  });

  test('bookless lookups cannot treat an invented or quoted ID as consent',
      () async {
    final book = Book.mock().copyWith(id: 12, filePath: 'one.epub');
    final prompts = <int>[];
    final titled = book.copyWith(title: '甲，别说不');
    final allowed = BookSearchConsent(confirm: (_) async => true);
    expect(await allowed.allows(titled, '全库搜索，排除《甲，别说不》'), isFalse);
    expect(await allowed.allows(titled, '只查《甲，别说不》'), isTrue);
    final access = BookSearchConsent(confirm: (book) async {
      prompts.add(book.id);
      return false;
    });
    expect(await access.allows(book, 'Search #12'), isTrue);
    expect(await access.allows(book, '不要查 #12，只查 #13'), isFalse);
    expect(
        await access.allows(book, '不要查 #12，只查 #13', attached: true), isFalse);
    expect(await access.allows(book, '查这本书', attached: true), isTrue);
    expect(
        await access.allows(book.copyWith(title: '甲'), '别查《甲》，只查《乙》',
            attached: true),
        isFalse);
    expect(await access.allows(book, '不要查 #13，只查 #12'), isTrue);
    expect(await access.allows(book, 'Look up #12 but exclude #12'), isFalse);
    expect(await access.allows(book, 'Do not look up #12, only #13'), isFalse);
    expect(await access.allows(book, '查书号 12'), isTrue);
    expect(await access.allows(book, 'Search #123'), isFalse);
    expect(prompts, isEmpty);
    expect(await access.allows(book, 'Summarize “#12”'), isFalse);
    expect(await access.allows(book, "Look up '#12'"), isFalse);
    expect(await access.allows(book, '查找‘#12’一词'), isFalse);
    expect(await access.allows(book, 'Try again'), isFalse);
    expect(prompts, [12]);
    final next = BookSearchConsent(confirm: (_) async => true);
    expect(await next.allows(book, 'Look up this book'), isTrue);
  });

  test('a list of excluded books stays excluded through each separator',
      () async {
    final access = BookSearchConsent(
        confirm: (_) async => fail('An excluded book must not be offered'));
    Book item(int id, String title) =>
        Book.mock().copyWith(id: id, title: title);
    for (final query in [
      '不要查 #7，#8，只查 #10',
      'Do not search #7, #8 or #9. Only search #10.',
      '排除書號 7；書號 8、書號 9，只看書號 10',
      '比较过 #7 和 #8，只查 #10',
      '别查 #7、#8 只查 #10',
    ]) {
      expect(await access.allows(item(8, '乙'), query), isFalse, reason: query);
      expect(await access.allows(item(10, '丁'), query), isTrue, reason: query);
    }
    const titles = '别查《甲》，《乙》或《丙》，只查《丁》';
    expect(await access.allows(item(8, '乙'), titles), isFalse);
    expect(await access.allows(item(8, '乙'), titles, attached: true), isFalse);
    expect(await access.allows(item(11, '戊'), titles, attached: true), isFalse);
    expect(await access.allows(item(10, '丁'), titles, attached: true), isTrue);
    expect(await access.allows(item(8, '乙'), '查 #7，#8 和 #9'), isTrue);
    expect(await access.allows(item(8, '乙'), '排除 #7，#8 和 #9'), isFalse);
  });

  test(
      'queued requests cannot gain skills, source tools or memories and pins survive reopening',
      () async {
    final root = await Directory.systemTemp.createTemp('reader-turn-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    final ref = _LocalRef();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      ref.container.dispose();
      await server.close(force: true);
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response
          .write(jsonEncode({'status': 'completed', 'output_text': 'Done'}));
      await request.response.close();
    });
    final service = AiProvider(
        id: 'one',
        title: 'Local',
        model: 'same',
        models: const ['same', 'next'],
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        apiKeys: const [AiApiKey(id: 'a', key: 'dummy')]);
    Prefs()
      ..saveAiProviders([service])
      ..selectedAiService = service.id
      ..enabledAiToolIds = ['notes_search']
      ..autoChatTitles = false;
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    final settings = SessionTools(chat.ensureSessionId());
    await settings.setSkillIds({'terms', 'critique'});
    await const PersonalMemory('1', 'One local preference', [], true, null)
        .save();
    await const PersonalMemory('2', 'Another local preference', [], true, null)
        .save();
    const first = AiRoute(providerId: 'one', model: 'same');
    const next = AiRoute(providerId: 'one', model: 'next');
    chat.selectSessionRoute(first);
    final outgoing = chat.sendMessageStream('Find my notes', ref, false,
        scenario: AiScenario.chat,
        route: first,
        turnSelection: (skillIds: {'critique'}, memoryIds: {'1'}, sources: {}));
    await settings.setSkillIds(null);
    Prefs().enabledAiToolIds = ['notes_search', 'reading_history'];
    await const PersonalMemory('3', 'Added while queued', [], true, null)
        .save();
    await outgoing.drain<void>();
    final sent = requests.single;
    expect(sent['tools'].single['name'], LoadReadingSkill.id);
    expect(sent['tools'].single['parameters']['properties']['skill']['enum'],
        ['critique']);
    expect(jsonEncode(sent), contains('One local preference'));
    expect(jsonEncode(sent), isNot(contains('Another local preference')));
    expect(jsonEncode(sent), isNot(contains('Added while queued')));
    expect(chat.usedMemories, {'1'});
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.modelChoice?.explicit, isTrue);
    expect(saved.modelChoice?.endpoint, modelEndpoint(service, 'same'));
    final history = jsonEncode(saved.toJson());
    for (final secret in [
      'One local preference',
      '127.0.0.1',
      'dummy',
      'turnSelection'
    ]) {
      expect(history, isNot(contains(secret)));
    }
    chat.clear();
    chat.loadHistoryEntry(saved);
    expect(chat.sessionRoute, first);
    await setAiRoute(AiScenario.chat, next);
    chat.clear();
    chat.loadHistoryEntry(saved);
    expect(chat.sessionRoute, first);
    expect(
        resolveAiProvider(
            [service.copyWith(url: 'https://other.invalid')], AiScenario.chat,
            override: chat.sessionRoute),
        isNull);
    expect(
        resolveAiProvider(
            [service.copyWith(protocol: AiProtocol.openai)], AiScenario.chat,
            override: chat.sessionRoute),
        isNull);
    chat.selectSessionRoute(null);
    final second = chat.sendMessageStream('No notes', ref, false,
        scenario: AiScenario.chat, route: next);
    await PersonalMemory.find('2')!.forget();
    await second.drain<void>();
    expect(requests.last['model'], 'next');
    expect(chat.usedMemories, {'1', '3'});
    expect(
        jsonEncode(requests.last), isNot(contains('Another local preference')));
    final followed = (await AiHistoryStore.readHistory()).single;
    expect(followed.modelChoice?.explicit, isFalse);
    await setAiRoute(AiScenario.chat, first);
    chat.clear();
    chat.loadHistoryEntry(followed);
    expect(chat.sessionRoute, isNull);
    expect(
        resolveAiProvider(ref.read(aiProvidersProvider), AiScenario.chat,
                override: chat.sessionRoute)
            ?.model,
        'same');
  });
}
