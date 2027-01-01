import 'dart:convert';
import 'ai_failure.dart';

import 'package:anx_sync_core/chat_transcript.dart';

typedef _Map = Map<String, dynamic>;

/// Unknown tools can only report a generic operation and its status.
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

// Only server-produced search results can contribute an excerpt. Never
// serialize a whole row, a raw locator, the tool arguments or a provider error.
const _searches = {'search_book', 'search_notes', 'search_web'};
const _indexStates = {
  'ready',
  'limited',
  'missing',
  'stale',
  'empty',
  'unavailable',
  'failed'
};
const _methods = {'keyword', 'semantic', 'hybrid', 'none'};
const _authors = {
  '读者想法': 'thought',
  '我的想法': 'thought',
  'AI 回复': 'reply',
  '读者笔记': 'note',
  '书签': 'bookmark',
};
final _sensitive = RegExp(
  r'\b(?:bearer\s+|(?:sk|tvly)-[\w-]{6,}|(?:api[_-]?key|access[_-]?token|'
  r'refresh[_-]?token|authorization|token|password|secret|signature|'
  r'x-amz-signature|x-goog-signature|credential|session[_-]?id|auth|sig|key)"?\s*[:=])'
  r'|https?://[^/\s]+@|<(?:think|tool-step|think-block|script|style|iframe|html|img|svg)\b'
  r'|(?:Format|Socket|Http|Client|Timeout)Exception\b|Traceback \(most recent call last\)',
  caseSensitive: false,
);

/// Apply the same redaction to public receipts and transient tool summaries.
String? safeToolText(Object? value, int limit) {
  if (value is! String || value.isEmpty) return null;
  final text = value
      .replaceAll(RegExp(r'[\x00-\x1f\x7f\s\u202a-\u202e\u2066-\u2069]+'), ' ')
      .trim();
  if (text.isEmpty || _sensitive.hasMatch(text)) return null;
  final chars = text.runes.take(limit + 1).toList();
  return chars.length <= limit
      ? text
      : '${String.fromCharCodes(chars.take(limit))}…';
}

Uri? _publicLink(Object? value) {
  if (value is! String ||
      value.length > 2048 ||
      RegExp(r'[\x00-\x1f\x7f\s\\]').hasMatch(value)) return null;
  try {
    final link = Uri.tryParse(value);
    if (link == null ||
        !{'https', 'http'}.contains(link.scheme) ||
        link.host.isEmpty ||
        link.userInfo.isNotEmpty ||
        link.port < 1 ||
        link.port > 65535 ||
        _sensitive.hasMatch(Uri.decodeComponent(value))) return null;
    return link;
  } on FormatException {
    return null;
  } on ArgumentError {
    // Invalid percent escapes throw ArgumentError in Uri.decodeComponent.
    return null;
  }
}

_Map? _source(String name, Map row, {required bool saved}) {
  if (name == 'search_web') {
    if (saved && row['kind'] != 'web') return null;
    final link = _publicLink(row['url']);
    if (link == null) return null;
    return {
      'kind': 'web',
      'url': link.toString(),
      'title': safeToolText(row['title'], 120) ?? link.host,
    };
  }
  final chapter = name == 'read_chapter' && !saved;
  final excerpt = safeToolText(row[chapter ? 'content' : 'excerpt'], 200);
  if (excerpt == null) return null;
  final kind = name == 'search_notes'
      ? (saved ? row['kind'] : _authors[row['author']])
      : 'passage';
  if (name == 'search_notes' && !_authors.containsValue(kind)) return null;
  if (saved && row['kind'] != kind) return null;
  final index = row['index'];
  return {
    'kind': kind,
    if (index is int && index > 0 && index <= 999999) 'index': index,
    if (safeToolText(row['bookTitle'], 100) case final title?) 'bookTitle': title,
    if (safeToolText(row[chapter ? 'title' : 'chapter'], 100) case final location?)
      'chapter': location,
    'excerpt': excerpt,
  };
}

/// If a web selector returned an unusable decision, keep up to its usual
/// three real hits. Interleave ranks so a revised search is represented.
/// Only already received, public results are eligible. No agent output,
/// earlier trail, book passage or raw search response is a candidate.
List<_Map> rankedWebEvidence(List<List<_Map>> searches) {
  final chosen = <String, _Map>{};
  for (var rank = 0; searches.any((rows) => rank < rows.length); rank++) {
    for (final rows in searches) {
      if (rank >= rows.length) continue;
      final row = rows[rank];
      final link = _publicLink(row['url']);
      final snippet = safeToolText(row['snippet'], 600);
      if (link == null || snippet == null) continue;
      chosen.putIfAbsent(link.toString(), () => {
        'url': link.toString(),
        'title': safeToolText(row['title'], 180) ?? link.host,
        'snippet': snippet,
      });
      if (chosen.length == 3) return chosen.values.toList();
    }
  }
  return chosen.values.toList();
}

void _details(_Map step, String name, Map result, {required bool saved}) {
  if (!_searches.contains(name) && name != 'read_chapter') return;
  if (_searches.contains(name) &&
      const {'main', 'agent'}.contains(result['executor'])) {
    step['executor'] = result['executor'];
  }
  if (name == 'search_web' && step['executor'] == 'agent' &&
      result['selectionIssue'] == 'agent_format') {
    step['selectionIssue'] = 'agent_format';
  }
  if (name == 'search_book') {
    if (_methods.contains(result['retrieval']))
      step['retrieval'] = result['retrieval'];
    if (_indexStates.contains(result['indexStatus']))
      step['indexStatus'] = result['indexStatus'];
  }
  final title = safeToolText(result['bookTitle'], 100);
  if (name != 'search_web' && title != null) {
    step['bookTitle'] = title;
  }
  if (step['retrieval'] == 'none' ||
      (step['indexStatus'] != null &&
          !const {'ready', 'limited'}.contains(step['indexStatus']))) return;
  final rows = saved
      ? result['details']
      : switch (name) {
          'search_book' => result['passages'],
          'search_notes' => result['notes'],
          'search_web' => result['results'],
          _ => [result],
        };
  if (rows is! List) return;
  final details = <_Map>[];
  for (final row in rows.take(50).whereType<Map>()) {
    final source = _source(name, row, saved: saved);
    if (source != null) details.add(source);
    if (details.length == 6) break;
  }
  if (details.isNotEmpty) step['details'] = details;
}

_Map toolReceipt(String name, String status, [Map? result]) =>
    _receipt(name, status, result);

_Map _receipt(String name, String status, Map? result,
    {bool saved = false, bool native = false}) {
  final step = <String, dynamic>{
    'name': _known.contains(name) ? name : 'other',
    'status': const {'success', 'pending', 'failed', 'skipped'}.contains(status)
        ? status
        : 'unknown',
  };
  if (!native && (status == 'failed' || status == 'skipped')) {
    final code = result?['code'];
    if (AiFailure.description(code) case final message?) {
      step.addAll({'code': code, 'message': message});
    }
  }
  if (status != 'success' || result == null || !_known.contains(name))
    return step;
  if (!native) _details(step, name, result, saved: saved);
  if (name == 'load_reading_skill') {
    final id = result['skill'], label = result['skillName'];
    if (id is String && RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      step['skill'] = id;
      if (label is String &&
          label.length <= 80 &&
          !label.contains(RegExp(r'[\r\n]')) &&
          !_sensitive.hasMatch(label)) {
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

Iterable<String> completedCalculations(Iterable<_Map> steps) sync* {
  for (final step in steps) {
    if (step['status'] == 'success' && step['name'] == 'calculator' &&
        step['expression'] != null && step['result'] != null) {
      yield '${step['expression']} = ${step['result']}';
    }
  }
}

/// Use only the server's public receipts. Never display raw arguments or
/// text from a private envelope, even if a model forgot its closing tag.
String incompleteToolAnswer(List<_Map> steps) {
  final completed = steps.where((r) => r['status'] == 'success').length;
  final failed = steps.where((r) => r['status'] == 'failed').length;
  final skipped = steps.where((r) => r['status'] == 'skipped').length;
  final reason = steps.where((r) => r['status'] == 'failed' ||
      r['status'] == 'skipped' && r['code'] != 'tool_untested').firstOrNull;
  return [
    if (reason != null) ...[
      '模型没有返回回复正文。${reason['message'] ?? ''}',
      '已完成 $completed 项，失败 $failed 项，跳过 $skipped 项。'
    ] else
      '模型没有返回回复正文。工具执行成功 $completed 项，失败 $failed 项，跳过 $skipped 项。',
    ...completedCalculations(steps),
  ].join('\n');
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
          _receipt(name, status, item, saved: true),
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
      _receipt(step.name, step.status, _nativeResult(step), native: true),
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
