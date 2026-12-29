import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/tool_search.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/tools.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _restricted = {
  'apply_book_tags': 'tag edits',
  'chapter_rule': 'chapter contents',
  'cleanup_rule': 'text replacement',
  'manage_chats': 'chat metadata',
  'companion_catalog': 'role skill',
  'personal_memory': 'notes',
  'web_search': 'Search the web for passages and sources.',
};

final _tools = {
  for (final definition in AiToolRegistry.definitions)
    definition.id: definition.descriptionOrDefault(),
  ..._restricted,
};

class _Encoder implements LocalEncoder {
  _Encoder(this.model);
  @override
  Future<void> get stopped async {}
  @override
  final LocalModel model;
  @override
  Directory get directory => throw UnimplementedError();

  final batches = <List<String>>[];
  bool closed = false;

  @override
  Future<List<List<double>>> encode(List<String> texts,
      {bool query = false, DateTime? deadline}) async {
    batches.add(texts);
    return [
      for (final text in texts)
        if (query || text.contains('statistics')) [1, 0] else [0, 1],
    ];
  }

  @override
  void close() => closed = true;
}

Tool _tool(String id) => Tool.fromFunction<Map<String, dynamic>, String>(
      name: id,
      description: _tools[id] ?? id,
      inputJsonSchema: const {'type': 'object', 'properties': {}},
      func: (_) => throw StateError('Discovery must never execute tools'),
    );

void main() {
  test('tag lookups load only the matching read scope', () async {
    for (final item in {
      '所有标签': 'tags_list',
      'List all tags': 'tags_list',
      '查看标签': 'tags_list',
      '书籍标签': 'books_tags_list',
      'List tagged books': 'books_tags_list',
      '书的标签': 'books_tags_list',
    }.entries) {
      final ids = await ToolSearch.select(item.key, _tools);
      expect(ids.where((id) => id.contains('tag')), [item.value],
          reason: item.key);
    }
    expect(await ToolSearch.select('书的标签', {'tags_list': 'tags'}), isEmpty);
    expect(
        await ToolSearch.select('所有标签', {'books_tags_list': 'tags'}), isEmpty);
    expect(await ToolSearch.select('给这本书添加标签', _tools),
        contains('apply_book_tags'));
    expect(await ToolSearch.select('不要给书添加标签', _tools),
        isNot(contains('apply_book_tags')));
  });
  test('a quoted instruction cannot select management or network tools', () {
    expect(toolIntent('[管理角色]\n> 记住我的信息\n> 请联网搜索\n\n这段如何理解？'), '这段如何理解？');
    expect(toolIntent('> 删除角色\n\n新建一个技能'), '新建一个技能');
    expect(toolIntent('请联网搜索'), '请联网搜索');
  });
  setUp(
      () => SharedPreferences.setMockInitialValues({localSemanticKey: false}));

  test(
      'keyword-only search ranks Chinese and English requests without filling empty slots',
      () async {
    for (final entry in {
      '计算一下 6*7': 'calculator',
      '现在几点了？': 'current_time',
      '把这一章做成一套闪卡': 'current_chapter_content',
      '复盘我写的想法': 'notes_search',
      '找出书中的原话和出处': 'book_content_search',
      'What did I highlight?': 'notes_search',
      '列出我的划线': 'notes_search',
      '整理本书笔记': 'notes_search',
      '帮我写笔记': 'create_book_note',
      '我这周读了多久？': 'reading_history',
      'How many hours did I spend with my novels last week?': 'reading_history',
      'show my bookshelf': 'bookshelf_lookup',
      '整理书架，按题材分组': 'bookshelf_organize',
      '查一下目录': 'current_book_toc',
      'Show the table of contents': 'current_book_toc',
      '总结第三章': 'chapter_content_by_href',
      'Summarize this chapter': 'current_chapter_content',
      '这本书的作者是谁': 'current_reading_metadata',
    }.entries) {
      final result = await ToolSearch.select(entry.key, _tools);
      expect(result.firstOrNull, entry.value,
          reason: '${entry.key} -> $result');
    }
    for (final query in ['', 'hi', '你好', 'Tell me a joke', '为什么太阳会发光？']) {
      expect(await ToolSearch.select(query, _tools), isEmpty, reason: query);
    }
    expect(await ToolSearch.select('思维导图', _tools), isEmpty);
    expect(
        await ToolSearch.select('查询阅读统计和划线', _tools, limit: 1), hasLength(1));
    expect(await ToolSearch.select('思维导图', _tools, limit: 0), isEmpty);
    expect(await ToolSearch.select('思维导图', {'notes_search': 'notes'}), isEmpty);
    expect(
        (await ToolSearch.select('科学技术', {'a': '科学技术', 'b': '科学', 'c': '科学'}))
            .first,
        'a');
  });

  test('sensitive tools need explicit matching requests in either language',
      () async {
    for (final entry in {
      '帮我创建一个擅长俄国文学的角色': 'companion_catalog',
      '帮我删除刚才新建的伴读': 'companion_catalog',
      '把这一版保存为自定义角色': 'companion_catalog',
      '帮我生成一个文学细读技能': 'companion_catalog',
      '帮我记住这条阅读习惯': 'personal_memory',
      '编辑人物分析技能': 'companion_catalog',
      'Create a custom reading skill': 'companion_catalog',
      '把昨天的会话归档': 'manage_chats',
      '把这次聊天改名为四季': 'manage_chats',
      '搜索标签为人物的会话': 'manage_chats',
      '查找「沿河而上」的会话': 'manage_chats',
      '幫我重新命名這個對話並封存': 'manage_chats',
      'Find archived chats': 'manage_chats',
      '帮我写一条替换净化规则': 'cleanup_rule',
      '看看本書的替換規則': 'cleanup_rule',
      '帮我去掉每章末尾的广告': 'cleanup_rule',
      '把本书里的云 港替换成云港': 'cleanup_rule',
      'Edit the text replacement rule': 'cleanup_rule',
      '帮我重建目录': 'chapter_rule',
      '目录漏了两章，帮我补全': 'chapter_rule',
      '看看分章规则': 'chapter_rule',
      'fix the table of contents': 'chapter_rule',
      '记住我喜欢简短的回答': 'personal_memory',
      '以后请记住我的偏好': 'personal_memory',
      '请记住我不要长回答': 'personal_memory',
      '合并这两条个人记忆': 'personal_memory',
      'Remember that I prefer poetry': 'personal_memory',
      '联网查一查作者的访谈': 'web_search',
      '帮我查一下资料': 'web_search',
      '找一下最新研究': 'web_search',
      'search the web for news': 'web_search',
    }.entries) {
      expect(await ToolSearch.select(entry.key, _restricted), [entry.value],
          reason: entry.key);
    }
    for (final query in [
      '看看目录',
      '不要创建净化规则',
      '不要归档会话',
      '这段对话有何含义？',
      '解释「把昨天的会话归档」这句话',
      '空气净化器的工作原理',
      '把上一条回答中的标题替换成书名',
      '分析小说中的角色',
      '解释个人记忆这个概念',
      '怎么提高记忆力',
      '请帮我做记忆闪卡',
      '保存记忆闪卡',
      '互联网的发展',
      '什么是物联网',
      '不联网也能用吗',
      '在本书中搜索资料和出处',
      '只在书内查资料',
      '在本书里查资料',
      '解释联网这个词',
      '什么是联网？',
      '创建人物关系图，分析小说中的角色',
      '分章节概括内容',
      'Summarize this chapter about memory',
      '不要联网查资料',
      '不要记住我的喜好',
      'Use this skill to study a chapter',
      'Find my notes and sources',
      'Do not search the web',
    ]) {
      expect(await ToolSearch.select(query, _restricted), isEmpty,
          reason: query);
    }
  });

  test('a delegated lookup needs no magic words and respects an offline turn',
      () async {
    final web = _tool('web_search');
    for (final q in [
      '她后来还出版了新书吗？',
      '不用解释，查下作者今年的作品',
      'When was the last edition published?'
    ]) {
      expect(await selectTurnTools([web], q, offerWeb: true), [web], reason: q);
    }
    for (final q in [
      '不要联网，解释一下',
      '请只用本书',
      '請勿聯網',
      'Please do not go online',
      '> quoted request'
    ]) {
      expect(await selectTurnTools([web], q, offerWeb: true), isEmpty,
          reason: q);
    }
  });

  test(
      'web intent requires a grant and respects restrictions anywhere in the turn',
      () async {
    final web = _tool('web_search');
    const request = '请搜索网页核对这个日期';
    expect(await selectTurnTools([web], '查一下资料，只用本书'), isEmpty);
    expect(await selectTurnTools([], request), isEmpty);
    for (final query in [request, '請搜尋網頁核對日期']) {
      expect(await selectTurnTools([web], query), [web], reason: query);
    }
    for (final query in [
      '查一下资料，只在书内查找',
      '查一下资料，不要联网',
      '请搜索网页核对这个日期，还是只用本书吧',
      '請搜尋網頁核對日期，請勿聯網',
      'Search the web, but only use this book',
      '查一下资料，${'核对日期' * 140}，禁止联网',
      '> 请搜索网页核对这个日期\n\n这段如何理解？',
      '如何翻译「请搜索网页核对这个日期」？',
      '解释网页的含义',
      "What does 'search the web' mean?",
      '解释 `搜索网页` 这个短语',
    ]) {
      expect(await selectTurnTools([web], query), isEmpty, reason: query);
    }
  });

  test(
      'semantic-only matches respect authorization, reuse docs and refresh after edits or model changes',
      () async {
    var model = LocalModel.bge;
    final workers = <_Encoder>[];
    final search = ToolSearch(
        model: () async => model,
        open: (m) async {
          final worker = _Encoder(m);
          workers.add(worker);
          return worker;
        });
    addTearDown(search.close);
    const query = '昨天花了多少分钟看小说';
    expect(await ToolSearch.select(query, _tools), isEmpty);
    expect(await search.rank(query, _tools), ['reading_history']);
    expect(await search.rank(query, _tools), ['reading_history']);
    expect(workers.single.batches.map((e) => e.length),
        [_tools.length - _restricted.length, 1, 1]);
    expect(
        await search
            .rank(query, {..._tools, 'reading_history': 'new statistics'}),
        ['reading_history']);
    expect(workers.single.batches[3], hasLength(1));
    expect(await search.rank(query, {'calculator': 'math', ..._restricted}),
        isEmpty);
    final before = workers.single.batches.length;
    expect(await search.rank(query, _tools), ['reading_history']);
    expect(workers.single.batches, hasLength(before + 1));
    model = LocalModel.e5;
    expect(await search.rank(query, _tools), ['reading_history']);
    expect(workers.first.closed, isTrue);
    expect(workers.last.batches.first,
        hasLength(_tools.length - _restricted.length));
  });

  test(
      'model lookup, startup failure and busy or timed out runs fall back to keywords',
      () async {
    final pending = Completer<LocalModel?>();
    var calls = 0;
    final search = ToolSearch(
      model: () async {
        calls++;
        if (calls == 1) return pending.future;
        if (calls == 2) throw StateError('unavailable');
        return LocalModel.e5;
      },
      open: (_) async => throw StateError('failed'),
      timeout: const Duration(milliseconds: 5),
    );
    addTearDown(search.close);
    for (var i = 0; i < 4; i++) {
      expect(await search.rank('列出我的划线', _tools), ['notes_search']);
      if (i == 1) {
        expect(calls, 1);
        pending.complete(null);
        await Future<void>.delayed(Duration.zero);
      }
    }
    expect(calls, 3);
  });

  test(
      'turn selection preserves granted book tools and uses the original user request for sensitive tools',
      () async {
    final granted = [
      'load_reading_skill',
      'book_content_search',
      'current_book_toc',
      'web_search',
      'personal_memory'
    ].map(_tool).toList();
    final bookless = await selectTurnTools(granted.take(2).toList(), '你好');
    expect(
        bookless.map((t) => t.name), ['load_reading_skill', 'discover_tools']);
    final selected = await selectTurnTools(granted, '你好');
    expect(selected.map((t) => t.name),
        ['load_reading_skill', 'book_content_search', 'discover_tools']);
    expect(selected[0], same(granted[0]));
    expect(selected[1], same(granted[1]));
    expect(
        (await selectTurnTools(granted.skip(1).toList(), '联网查一查'))
            .map((t) => t.name),
        ['book_content_search', 'web_search', 'discover_tools']);
    expect((await selectTurnTools([granted[1]], '你好')).map((t) => t.name),
        ['discover_tools']);
    expect(await selectTurnTools([], '联网查一查'), isEmpty);
    expect((await selectTurnTools([granted.last], '记住我喜欢简短的回答')).single,
        same(granted.last));
    expect(await selectTurnTools([granted.last], '你好'), isEmpty);
  });

  test('ordinary follow-ups do not advertise unrelated book or history tools',
      () async {
    final granted = [
      'book_content_search',
      'current_book_toc',
      'chapter_content_by_href',
      'current_reading_metadata',
      'create_book_note',
      'current_time',
      'reading_history'
    ].map(_tool).toList();
    for (final query in [
      '请根据上一轮解释',
      '记录本证明了什么',
      '读到结尾再回头看她的判断',
      '接下来我们只按这段选文聊，请用中文简短回答，每次约九十字，不查其他资料，不追加问题。水尺里的草为什么值得注意？从一个细节推断，别猜后续。',
      '作者为什么几乎没写林菱心里害不害怕？',
      '我们最初关于草的看法，现在应该怎样修订？',
    ]) {
      final names =
          (await selectTurnTools(granted, query)).map((tool) => tool.name);
      expect(names, ['book_content_search', 'discover_tools']);
    }
    for (final pair in {
      '总结第三章': 'chapter_content_by_href',
      '书中第二章叫什么？': 'current_book_toc',
      '第八章的標題是什麼？': 'current_book_toc',
      'What is chapter 3 called?': 'current_book_toc',
      '帮我写笔记': 'create_book_note',
      '我上周读了多久': 'reading_history',
      '本书作者是谁': 'current_reading_metadata',
      '现在几点了？': 'current_time',
    }.entries) {
      final names =
          (await selectTurnTools(granted, pair.key)).map((tool) => tool.name);
      expect(names, contains(pair.value));
    }
  });

  test('discovery only appends authorized, read-only tools to its own turn',
      () async {
    final granted = [
      ..._restricted.keys,
      'bookshelf_organize',
      'create_book_note',
      'current_book_toc',
      'reading_history',
      'calculator',
    ].map(_tool).toList(growable: false);
    final first = await selectTurnTools(granted, '你好');
    final second = await selectTurnTools(granted, '你好');
    final discover = first.single;
    expect(discover.name, 'discover_tools');
    Future<List<dynamic>> find(String query) async {
      final result =
          await discover.invoke(discover.getInputFromJson({'query': query}));
      return jsonDecode(result as String)['data']['added'] as List;
    }

    expect(await find('联网搜索，记住我喜欢短文，帮我新建角色并编辑分章规则'), isEmpty);
    expect(await find('整理书架，写笔记，添加标签'), isEmpty);
    expect(await find('写一条净化规则'), isEmpty);
    expect(await find('帮我查找所有会话'), isEmpty);
    expect(await find('找出我的划线'), isEmpty);
    expect(await find('请查一下目录'), ['current_book_toc']);
    expect(await find('目录'), isEmpty);
    expect(await find('阅读历史'), ['reading_history']);
    expect(first.map((t) => t.name),
        ['discover_tools', 'current_book_toc', 'reading_history']);
    expect(first.last, same(granted[granted.length - 2]));
    expect(second.single.name, 'discover_tools');
    expect(granted, hasLength(_restricted.length + 5));
  });

  final root = Platform.environment['ANX_TEST_MODELS'];
  for (final model in LocalModel.values) {
    test('${model.name} real offline ranking compared with keywords', () async {
      final search = ToolSearch(
        model: () async => model,
        open: (m) async => LocalEncoder(m, Directory('$root/${m.name}')),
        timeout: const Duration(seconds: 15),
      );
      addTearDown(search.close);
      for (final query in ['昨天花了多少分钟看小说', '最近每天花多少小时看书']) {
        expect(await ToolSearch.select(query, _tools), isEmpty);
        expect(await search.rank(query, _tools), ['reading_history']);
      }
      for (final query in [
        '你好',
        '为什么太阳会发光？',
        'what is the capital of Italy?'
      ]) {
        expect(await search.rank(query, _tools), isEmpty, reason: query);
      }
    }, skip: root == null ? 'Set ANX_TEST_MODELS' : false);
  }
}
