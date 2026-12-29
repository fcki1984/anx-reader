import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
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
      'a one-turn exclusion is distinct from missing context or a revoked chat grant',
      () {
    Prefs().enabledAiToolIds = ['notes_search', 'current_book_toc'];
    final answer = toolAvailabilityForTurn(
        'Which tools are available?', [], 'old',
        allowedIds: {'current_book_toc'})!;
    final state = jsonDecode(answer.substring(answer.indexOf('{')));
    expect(state['disabledThisTurn'], ['notes_search']);
    expect(state['enabledButContextMissing'], ['current_book_toc']);
    expect(state['disabledInChat'], isEmpty);
  });

  test('status questions exclude quoted instructions and actual tasks', () {
    for (final query in [
      '你有哪些工具？',
      '你有替换规则工具吗？',
      '再看看现在有没有这个工具',
      '替换净化工具现在可用吗',
      '你有沒有替換規則工具？',
      'Can you see the text replacement tool?',
      'Which tools are available?',
    ]) {
      expect(toolAvailabilityForTurn(query, [], 'old'), isNotNull,
          reason: query);
    }
    for (final query in [
      '> 是否发现替换规则工具\n\n请翻译这段话',
      '列出本书的净化规则',
      '帮我创建一条替换规则',
      '用替换规则工具查询本书规则',
      '有没有替换工具？有的话请帮我写一条规则。',
      '有哪些工具可以使用？请帮我分析第二章。',
      '请根据上一轮解释',
    ]) {
      expect(toolAvailabilityForTurn(query, [], 'old'), isNull, reason: query);
    }
  });

  test(
      'live access overrides stale chat replies without exposing callable tools',
      () async {
    final ref = _LocalRef();
    addTearDown(ref.container.dispose);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': 'fixture'}
            ],
          }
        ]
      }));
      await request.response.close();
    });
    final provider = AiProvider(
        id: 'test',
        title: 'Fixture',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Future<Map<String, dynamic>> ask(String question,
        {String session = 'old', int? bookId = 1, bool status = true}) async {
      final messages = [
        ChatMessage.humanText('替换规则工具呢？'),
        ChatMessage.ai('没有这个工具。'),
        ChatMessage.humanText(question),
      ];
      await aiGenerateStream(
        messages,
        useAgent: true,
        ref: ref,
        prepareChat: (_, __) async => messages,
        sessionId: session,
        explicitProvider: provider,
        sources: bookId == null ? null : ChatBookSources(bookId),
      ).drain<void>();
      final request = requests.last;
      expect(messages, hasLength(3));
      final input = request['input'] as List;
      expect(input.last['content'], question);
      if (!status) {
        expect(input, hasLength(3));
        return request;
      }
      expect(request.containsKey('tools'), isFalse);
      expect(input, hasLength(4));
      expect(input[2]['role'], 'system');
      final hint = input[2]['content'] as String;
      return jsonDecode(hint.substring(hint.indexOf('{')));
    }

    // Isolate the ordinary tool registry from the independent skill catalog.
    Prefs().useReadingSkills = false;
    const query = '是否发现替换规则工具';
    Prefs().enabledAiToolIds = [];
    expect((await ask(query))['disabledGlobally'], contains('cleanup_rule'));
    Prefs().enabledAiToolIds = ['cleanup_rule'];
    expect((await ask(query, bookId: null))['enabledButContextMissing'],
        ['cleanup_rule']);
    final reading = ref.read(currentReadingProvider.notifier);
    reading.start(
        CurrentReadingState(book: Book.mock().copyWith(filePath: 'test.epub')));
    expect((await ask(query, bookId: 2))['enabledButContextMissing'],
        ['cleanup_rule']);
    for (final session in ['old', 'new']) {
      expect((await ask('再看看现在有没有这个工具', session: session))['available'],
          ['cleanup_rule']);
    }
    final old = SessionTools('old');
    await old.setEnabled('cleanup_rule', false);
    expect((await ask('是否发现此工具'))['disabledInChat'], ['cleanup_rule']);
    expect((await ask(query, session: 'new'))['available'], ['cleanup_rule']);
    await old.followGlobal();
    expect((await ask(query))['available'], ['cleanup_rule']);
    final previous = requests.last;
    final task = await ask('帮我写一条替换规则', status: false);
    expect(task['tools'].single['name'], 'cleanup_rule');
    expect(task['instructions'], previous['instructions']);
    expect(task['prompt_cache_key'], previous['prompt_cache_key']);
    expect((await ask('查看本书的替换规则', status: false))['tools'].single['name'],
        'cleanup_rule');
    Prefs().enabledAiToolIds = ['tags_list', 'books_tags_list'];
    expect((await ask('你有哪些工具？'))['queryScopes']['query_tags'],
        unorderedEquals(['tags_list', 'books_tags_list']));
    final tags = (await ask('所有标签', status: false))['tools'].single;
    expect(tags['name'], 'query_tags');
    expect(tags['parameters']['properties'].keys, ['bookIds']);
    await old.setEnabled('books_tags_list', false);
    final dictionary = (await ask('所有标签', status: false))['tools'].single;
    expect(dictionary['name'], 'query_tags');
    expect(dictionary['parameters']['properties'], isEmpty);
    await old.followGlobal();
    Prefs().enabledAiToolIds = ['books_tags_list'];
    final assigned = (await ask('书籍标签', status: false))['tools'].single;
    expect(assigned['parameters']['required'], ['bookIds']);
    Prefs().enabledAiToolIds = ['reading_history', 'current_time'];
    final dated = await ask('这周读了多久？', status: false);
    expect(dated['tools'].single['name'], 'reading_history');
    expect(dated['tools'].single['description'], contains('comprehension'));
    expect(dated['instructions'], contains('Local date for record filters'));
    await old.setEnabled('current_time', false);
    final undated = await ask('这周读了多久？', status: false);
    expect(undated['instructions'],
        isNot(contains('Local date for record filters')));
    await old.setAllOff(true);
    expect((await ask(query))['toolsAndSkillsOff'], isTrue);
    expect((await ask('这周读了多久？', status: false)).containsKey('tools'), isFalse);
  });
}
