import 'dart:convert';

import 'package:anx_sync_core/chat_transcript.dart';

typedef _Map = Map<String, dynamic>;

/// Only a description of a call belongs in conversation details. In particular
/// no query, note, location, original output, error, proposal or HTML is copied.
const _known = {
  'calculator', 'current_time', 'discover_tools', 'query_tags',
  'bookshelf_lookup', 'reading_history', 'current_reading_metadata',
  'current_book_toc', 'read_chapter', 'list_chapter_rules',
  'list_cleanup_rules',
  'search_chat_metadata', 'manage_chats', 'bookshelf_organize',
  'apply_book_tags', 'create_book_note', 'companion_catalog', 'personal_memory',
  'chapter_rule', 'cleanup_rule', 'render_visualization', 'load_reading_skill',
  'search_book', 'search_notes', 'search_web',
  // Older native tools used separate names before being combined.
  'notes_search', 'book_content_search', 'web_search',
  'current_chapter_content',
  'chapter_content_by_href', 'tags_list', 'books_tags_list', 'tool_search',
};

_Map toolReceipt(String name, String status, [Map? result]) {
  final step = <String, dynamic>{
    'name': _known.contains(name) ? name : 'other',
    'status': const {'success', 'pending', 'failed'}.contains(status)
        ? status
        : 'unknown',
  };
  if (status != 'success' || result == null) return step;
  if (name == 'load_reading_skill') {
    final id = result['skill'], label = result['skillName'];
    if (id is String && RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      step['skill'] = id;
      if (label is String &&
          label.length <= 80 &&
          !label.contains(RegExp(r'[\r\n]'))) {
        step['skillName'] = label;
      }
    }
  }
  if (name == 'discover_tools' && result['added'] is List) {
    step['added'] = (result['added'] as List)
        .whereType<String>()
        .where(_known.contains)
        .take(3)
        .toList();
  }
  if (name == 'calculator') {
    final expression = result['expression'];
    final answer = num.tryParse(result['result'].toString());
    if (expression is String &&
        expression.length <= 160 &&
        RegExp(r'^[0-9+*/(). ^-]+$').hasMatch(expression) &&
        answer != null &&
        answer.isFinite) {
      step['expression'] = expression;
      step['result'] = answer;
    }
  }
  for (final field in [
    'returned',
    'total',
    'covered',
    'skippedOrShortened',
    'shortened',
    'totalEntries',
    'offset',
    'count',
    'characters'
  ]) {
    final n = result[field];
    if (n is int && n >= 0 && n <= 0x7fffffff) step[field] = n;
  }
  for (final field in [
    'complete',
    'truncated',
    'requiresConfirmation',
    'thoughtsDenied',
    'hasMore'
  ]) {
    if (result[field] is bool) step[field] = result[field];
  }
  for (final field in [
    'results',
    'items',
    'passages',
    'added',
    'records',
    'notes',
    'tags',
    'books',
    'entries'
  ]) {
    if (result[field] case final List rows) {
      step['returned'] ??= rows.length;
      break;
    }
  }
  if (name == 'read_chapter' && result['content'] is String) {
    step['characters'] = (result['content'] as String).length;
  }
  if (name == 'read_chapter' && result['page'] is int) {
    final page = result['page'] as int;
    if (page > 0 && page <= 999999) {
      step['page'] = page;
      if (result['originalPage'] == true) step['originalPage'] = true;
    }
  }
  return step;
}

/// The server records its own read-only summaries separately. Imported native
/// entries may contain encoded receipts in reasoning, never trust answer markup.
List<_Map> messageToolReceipts(Map message, Object? saved,
    {required bool allowLegacy}) {
  if (message['type'] != 'ai') return const [];
  if (saved is List) {
    return [
      for (final item in saved.whereType<Map>().take(120))
        if (item case {'name': String name, 'status': String status})
          toolReceipt(name, status, item),
    ];
  }
  final raw = message['reasoningContent'];
  final content = message['content'];
  final source = raw is String && raw.isNotEmpty
      ? raw
      : allowLegacy && content is String && content.contains('<think>')
          ? splitReasoningEnvelope(content).reasoningContent
          : '';
  if (!source.contains('<tool-step ')) return const [];
  return [
    for (final step in parseReasoningContent(source).toolSteps.take(120))
      toolReceipt(step.name, step.status, _nativeResult(step)),
  ];
}

Map? _nativeResult(ParsedToolStep step) {
  final raw = step.output;
  if (raw == null || raw.length > 256000 || step.status != 'success')
    return null;
  try {
    final parsed = jsonDecode(raw);
    if (parsed is Map &&
        parsed['name'] == step.name &&
        parsed['status'] == 'ok' &&
        parsed['data'] is Map) {
      return parsed['data'];
    }
  } on FormatException {
    // Older, unstructured receipts can still show the operation and status.
  }
  return null;
}
