import 'dart:convert';

import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/widgets/reading_page/text_replacement_page.dart';
import 'package:flutter/material.dart';

import 'ai_tool_registry.dart';
import 'base_tool.dart';

typedef CleanupSession = ({
  String bookKey,
  String title,
  BuildContext context,
  Future<List<String>> Function() chapter,
  VoidCallback refresh,
});

class CleanupRuleTool extends RepositoryTool<JsonMap, JsonMap> {
  CleanupRuleTool(this.session)
      : super(
          name: id,
          description:
              'Only on explicit request, list or propose display replacements for this EPUB only. '
              'Use examples supplied by the reader. Do not fetch book text for previews. '
              'Create requires find and replacement. Update requires an id from list and changed fields. '
              'The reader can edit, preview locally, then save. Never retry a cancellation.',
          inputJsonSchema: const {
            'type': 'object',
            'required': ['action'],
            'additionalProperties': false,
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['list', 'create', 'update']
              },
              'id': {'type': 'string'},
              'find': {
                'type': 'string',
                'description':
                    'Literal text or a Unicode multiline regex within one text node. No slashes.'
              },
              'replacement': {
                'type': 'string',
                'description':
                    r'Empty string removes matches. Regex supports $1, $2, etc.'
              },
              'regex': {'type': 'boolean'},
              'translation': {
                'type': 'boolean',
                'description': 'Target translated text instead of source text.'
              },
            },
          },
        );

  static const id = 'cleanup_rule';
  final CleanupSession Function() session;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<JsonMap> run(JsonMap input) async {
    final current = session();
    final rules = TextReplacement.load(strict: true);
    String version(List<TextReplacement> items) => jsonEncode([
          for (final item in items) [item.id, item]
        ]);
    // Bind the tool handle to this revision and order, not the stable sync ID.
    String ruleId(int i) => readingDigest([i, rules[i]]).substring(0, 16);
    final local = {
      for (final (i, rule) in rules.indexed)
        if (rule.book == current.bookKey) ruleId(i): i
    };
    final action = input['action'];
    if (action == 'list' && input.length == 1) {
      return {
        'rules': [
          for (final entry in local.entries)
            {'id': entry.key, ...(rules[entry.value].toJson()..remove('book'))}
        ],
      };
    }
    final index = local[input['id']];
    final old = index == null ? null : rules[index];
    final fields = {'find', 'replacement', 'regex', 'translation'};
    if (!(action == 'create' && !input.containsKey('id') ||
            action == 'update' && old != null) ||
        !input.keys.any(fields.contains) ||
        input.keys.any(
            (key) => key != 'id' && key != 'action' && !fields.contains(key)) ||
        input.values.contains(null)) {
      throw const FormatException('Invalid action, fields or rule id.');
    }
    final find = input['find'] ?? old?.find;
    final value = input['replacement'] ?? old?.replacement;
    final regex = input['regex'] ?? old?.regex ?? false;
    final translation = input['translation'] ?? old?.translation ?? false;
    if (find is! String ||
        find.isEmpty ||
        value is! String ||
        regex is! bool ||
        translation is! bool) {
      throw const FormatException('Check find, replacement and options.');
    }
    final draft = TextReplacement(find, value,
        book: current.bookKey, regex: regex, translation: translation);
    final accepted = await Navigator.of(current.context).push<TextReplacement>(
      MaterialPageRoute(
          builder: (_) => ReplacementEditor(
                bookKey: current.bookKey,
                title: current.title,
                chapter: current.chapter,
                initial: old,
                draft: draft,
              )),
    );
    if (accepted == null) return {'cancelled': true};
    final latest = session();
    if (!identical(latest.context, current.context) ||
        latest.bookKey != current.bookKey ||
        accepted.book != current.bookKey ||
        version(TextReplacement.load(strict: true)) != version(rules)) {
      throw StateError('Book or rules changed. Review the current rules.');
    }
    if (index == null) {
      rules.add(accepted);
    } else {
      rules[index] = accepted;
    }
    if (!await TextReplacement.save(rules)) throw StateError('Save failed.');
    current.refresh();
    return {
      'action': action,
      'id': ruleId(index ?? rules.length - 1),
      'enabled': accepted.enabled
    };
  }
}

final cleanupRuleToolDefinition = AiToolDefinition(
  id: CleanupRuleTool.id,
  displayNameBuilder: (l) => l.aiToolCleanupRuleName,
  descriptionBuilder: (l) => l.aiToolCleanupRuleDesc,
  agentDescription:
      'List and draft local EPUB text replacement rules for reader approval.',
  build: (context) => CleanupRuleTool(() {
    context.checkBook();
    final player = epubPlayerKey.currentState;
    if (player == null ||
        !player.ready ||
        player.book.id != context.sources?.bookId ||
        !player.book.filePath.toLowerCase().endsWith('.epub') ||
        !context.permits(CleanupRuleTool.id)) {
      throw StateError(
          'Open the original EPUB and enable text replacement rules.');
    }
    return (
      bookKey: cacheBookHash(player.book),
      title: player.book.title,
      context: player.context,
      chapter: player.replacementSample,
      refresh: () => readingPageKey.currentState?.refreshReplacements(),
    );
  }).tool,
);
