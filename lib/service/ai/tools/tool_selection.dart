import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:langchain_core/tools.dart';

import 'ai_tool_registry.dart';
import 'base_tool.dart';
import 'tool_search.dart';
import 'scoped_query.dart';
import 'visualization_tool.dart';

/// Only these read-only operations may be added by a model-generated query.
/// New tools, edits and network access require selection by the reader's turn.
const _discoverable = {
  'calculator',
  'current_time',
  'book_content_search',
  'bookshelf_lookup',
  'notes_search',
  'reading_history',
  'current_reading_metadata',
  'current_book_toc',
  'current_chapter_content',
  'chapter_content_by_href',
  'read_chapter',
  'query_tags',
  'tags_list',
  'books_tags_list',
};

Map<String, String> _descriptions(Iterable<Tool> tools) => {
      for (final tool in tools)
        for (final scope in ScopedQuery.scopes(tool))
          scope: AiToolRegistry.byId(scope)?.descriptionOrDefault() ??
              tool.description,
    };

/// An attached passage is evidence, never a request to change settings or
/// use the network. The composer prefixes each quoted line with '>'.
String toolIntent(String input) {
  final lines = input.split('\n');
  if (lines.length > 1 &&
      lines.first.startsWith('[') &&
      lines.first.endsWith(']')) {
    lines.removeAt(0);
  }
  return lines
      .where((line) => !line.trimLeft().startsWith('>'))
      .join('\n')
      .trim();
}

/// Relative dates belong with record lookups when the clock is authorized.
/// Do not add a changing timestamp to ordinary reading conversations.
String? turnLocalDate(String query, Iterable<String> enabled, {DateTime? now}) {
  if (!enabled.contains('current_time')) return null;
  final intent = toolIntent(query);
  if (RegExp(
          r'[幾几][点點]|[现現]在(?:的)?[時时][间間]|\b(?:clock|what time|time now|current time)\b',
          caseSensitive: false)
      .hasMatch(intent)) return null;
  if (!RegExp(
          r'昨天|昨日|前天|今天|今日|最近|近期|(?:上|本|[这這])(?:个|個)?(?:周|星期|月|年)|近.{1,4}天|\b(?:today|yesterday|recent(?:ly)?|(?:this|last|past) (?:\d+ )?(?:days?|weeks?|months?|years?))\b',
          caseSensitive: false)
      .hasMatch(intent)) return null;
  if (!(enabled.contains('reading_history') &&
          RegExp(r'[读讀]|看[书書]|[时時][长長]|多久|\bread(?:ing)?\b',
                  caseSensitive: false)
              .hasMatch(intent)) &&
      !(enabled.contains('notes_search') &&
          RegExp(r'[笔筆][记記]|[标標]注|[划畫劃][线線]|想法|\b(?:notes?|highlights?|annotations?)\b',
                  caseSensitive: false)
              .hasMatch(intent))) return null;
  return 'Local date for record filters: ${(now ?? DateTime.now()).toLocal().toIso8601String().split('T').first}.';
}

/// Ask about permissions without making any tool callable for that turn.
final _toolQuestion = RegExp(
  r'(?:有[没沒]有|你(?:[现現]在)?有|有哪[些几幾]|哪些|多少|什么|什麼|[发發][现現]|看[到見见]|找到|[识識][别別]|[检檢][测測]到|列出|列一[下列]|可用的?|能用的?|能[调調]用的?).{0,30}(?:工具|cleanup_rule)|'
  r'(?:工具|cleanup_rule).{0,16}(?:列表|清[单單]|[状狀][态態]|有哪|可用|能用|能[调調]用|[开開][启啟]|[启啟]用|[发發][现現]|看[到見见]|找到|[识識][别別])|'
  r'\b(?:what|which|list|available|(?:can you|do you|did you) (?:see|have|find|detect|access)).{0,48}\btools?\b|'
  r'\btools?\b.{0,30}\b(?:available|enabled|disabled|list|access|visible)\b',
  caseSensitive: false,
);
final _taskRequest = RegExp(
  r'(?:帮我|幫我|请|請|再|并|並|然后|然後|顺便|順便|直接|用它|用这个工具|用這個工具).{0,8}(?:写|寫|创建|建立|新建|修改|[编編][辑輯]|生成|查[询詢]|搜索|整理|分析|[总總][结結]|[删刪]除|[计計]算)|'
  r'(?:查看|列出|列一下|查询|查詢).{0,16}[规規][则則](?!工具)|'
  r'\b(?:please|and|then|also|use it to) (?:create|edit|update|delete|write|search|summarize|calculate)\b',
  caseSensitive: false,
);

String? toolAvailabilityForTurn(
    String query, List<Tool> granted, String? sessionId,
    {Set<String>? allowedIds}) {
  final intent = toolIntent(query);
  if (!_toolQuestion.hasMatch(intent) || _taskRequest.hasMatch(intent)) {
    return null;
  }

  final settings = SessionTools(sessionId);
  final global = Prefs().enabledAiToolIds.toSet();
  final enabled = settings.enabled.toSet();
  final excluded =
      allowedIds == null ? <String>{} : enabled.difference(allowedIds);
  final available = granted.expand(ScopedQuery.scopes).toSet();
  final state = {
    'available': available.toList(),
    'queryScopes': {
      for (final t in granted)
        if (ScopedQuery.values.any((q) => q.id == t.name))
          t.name: ScopedQuery.scopes(t).toList()
    },
    'enabledButContextMissing':
        enabled.difference(available).difference(excluded).toList(),
    if (excluded.isNotEmpty) 'disabledThisTurn': excluded.toList(),
    'disabledInChat': global.difference(enabled).toList(),
    'disabledGlobally': [
      for (final def in AiToolRegistry.definitions)
        if (!global.contains(def.id)) def.id
    ],
    'webSearch': available.contains('web_search'),
    'toolsAndSkillsOff': settings.allOff,
  };
  return 'Authoritative tool access for this chat now. Supersedes earlier replies. '
      'Answer the availability question only. Tools are intentionally not callable '
      'on this status check. Use history to resolve “this tool”; if unclear ask which. '
      'cleanup_rule = EPUB 替换净化规则 (text replacement rules); needs this chat’s EPUB open. '
      'It lists rules or drafts edits on an explicit request; local preview and save required. '
      'Web search requires separate opt-in. For disabledInChat, use the chat tools menu '
      'to re-enable the tool or follow global settings. ${jsonEncode(state)}';
}

/// Returns a request-local, growable list. The runner reads it again after
/// discovery, so the model only sees schemas for the tools it needs.
Future<List<Tool>> selectTurnTools(List<Tool> granted, String query,
    {bool bookAttached = false, bool offerWeb = false}) async {
  final available = {for (final tool in granted) tool.name: tool};
  final hasBook = bookAttached || available.containsKey('current_book_toc');
  final intent = toolIntent(query);
  if (ToolSearch.forbidsWeb(intent)) available.remove('web_search');
  if (turnLocalDate(intent, available.keys) != null)
    available.remove('current_time');
  final active = <Tool>[
    if (offerWeb && intent.isNotEmpty)
      if (available.remove('web_search') case final web?) web,
    // The model can choose to illustrate an implicit question, without keywords.
    if (available.remove(VisualizationTool.id) case final view?) view,
    if (available.remove('load_reading_skill') case final skill?) skill,
    if (hasBook)
      if (available.remove('book_content_search') case final search?) search,
  ];
  final matches =
      await ToolSearch.select(intent, _descriptions(available.values));
  // Query ranking decides membership, not schema order. Reordering the
  // same tools invalidates the response cache before the first message.
  for (final id in matches.toList()..sort()) {
    // Ambiguous two-character matches shouldn't inject entire schemas
    // mid-conversation. Discovery can still request these read-only tools.
    if (hasBook && RegExp(r'[\u3400-\u9fff]').hasMatch(intent)) {
      final hint = switch (id) {
        'current_time' =>
          r'[几幾][点點号號]|[时時][间間刻]|[钟鐘]|[日星]期|周[几幾]|[礼禮]拜|date|time|clock',
        'chapter_content_by_href' =>
          r'章|第.{1,6}[节節回]|[上下本这這]一?[节節]|chapter|href',
        'create_book_note' =>
          r'[笔筆][记記]|[记記]下|[记記]一[记記]|摘[录錄]|批注|note|highlight',
        'reading_history' =>
          r'阅读|閱讀|看[书書]|[时時][长長]|多久|[統统][計计]|[历歷]史|reading|minutes?|hours?',
        'current_reading_metadata' =>
          r'作者(?![为為]什[么麼]|[为為]何|怎[么麼]|怎[样樣]|如何)|[书書]名|[进進]度|[读讀]到哪|出版|元[数數][据據]|author|title|progress',
        _ => null,
      };
      if (hint != null &&
          !RegExp(hint, caseSensitive: false).hasMatch(intent)) {
        continue;
      }
    }
    final name = available.containsKey(id) ? id : ScopedQuery.nameForScope(id);
    if (available.remove(name) case final tool?) active.add(tool);
  }
  available.removeWhere((id, _) => !_discoverable.contains(id));
  if (available.isNotEmpty) {
    active.add(_DiscoverTools(active, available).tool);
  }
  return active;
}

class _DiscoverTools extends RepositoryTool<JsonMap, JsonMap> {
  _DiscoverTools(this.active, this.available)
      : super(
          name: 'discover_tools',
          description:
              'Find a missing read-only tool by task, e.g. book lookup, highlights, '
              'reading history, chapters, or tags. New tools become available '
              'on the next step. This does not execute them or change permissions.',
          inputJsonSchema: const {
            'type': 'object',
            'properties': {
              'query': {
                'type': 'string',
                'description': 'Short task description'
              },
            },
            'required': ['query'],
            'additionalProperties': false,
          },
        );

  final List<Tool> active;
  final Map<String, Tool> available;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<JsonMap> run(JsonMap input) async {
    final query = input['query'];
    if (input.length != 1 || query is! String || query.trim().isEmpty) {
      throw const FormatException('Expected one task description.');
    }
    final matches = await ToolSearch.select(
        query, _descriptions(available.values),
        limit: 3);
    final added = <String>[];
    for (final id in matches) {
      final name =
          available.containsKey(id) ? id : ScopedQuery.nameForScope(id);
      final tool = available.remove(name);
      if (tool == null) continue;
      active.add(tool);
      added.add(name);
    }
    return {'added': added};
  }
}
