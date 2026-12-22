import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:flutter/material.dart';

import 'ai_tool_registry.dart';
import 'base_tool.dart';

typedef ChapterRuleSession = ({
  Book book,
  EpubOutline outline,
  EpubWebViewController web,
  BuildContext context,
});

/// Compare title occurrences, not just distinct names. A recurring title
/// under another volume is legitimate and does not count as a duplicate.
class OutlineComparison {
  OutlineComparison(EpubOutline preview) {
    final occurrences = <String, int>{};
    String key(String value) =>
        value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
    void scan(List<TocItem> siblings) {
      final seen = <String>{};
      for (final item in siblings) {
        final title = key(item.label);
        matches.add(preview.previewLabel(item));
        occurrences.update(title, (n) => n + 1, ifAbsent: () => 1);
        if (!seen.add(title)) duplicates.add(preview.previewLabel(item));
        scan(item.subitems);
      }
    }

    void compare(List<TocItem> items, String parent) {
      for (final item in items) {
        final path = parent.isEmpty ? item.label : '$parent › ${item.label}';
        final title = key(item.label);
        final remaining = occurrences[title] ?? 0;
        if (remaining > 0) {
          occurrences[title] = remaining - 1;
        } else {
          missing.add(path);
        }
        compare(item.subitems, path);
      }
    }

    scan(preview.items);
    compare(preview.original, '');
  }
  final matches = <String>[], missing = <String>[], duplicates = <String>[];
}

class ChapterRuleTool extends RepositoryTool<JsonMap, JsonMap> {
  ChapterRuleTool(this.session)
      : super(
          name: 'chapter_rule',
          description:
              'Manage chapter rules only when requested in the current EPUB. '
              'list returns rule IDs. analyze samples publisher and body headings. '
              'preview a saved id, a draft pattern, or source supplement (preserves '
              'publisher titles), headings, original. create needs name and pattern. '
              'update or delete needs a custom id. apply needs saved id or source. '
              'All writes show the reader a confirmation. Saving does not apply. '
              'Do not retry a cancelled action.',
          inputJsonSchema: const {
            'type': 'object',
            'required': ['action'],
            'additionalProperties': false,
            'properties': {
              'action': {
                'type': 'string',
                'enum': [
                  'list',
                  'analyze',
                  'preview',
                  'create',
                  'update',
                  'delete',
                  'apply'
                ],
              },
              'source': {
                'type': 'string',
                'enum': ['supplement', 'original', 'headings', 'rule'],
              },
              'id': {'type': 'string'},
              'name': {'type': 'string'},
              'pattern': {
                'type': 'string',
                'description':
                    'Anchored ECMAScript regex for a trimmed paragraph, no surrounding slashes.',
              },
              'caseSensitive': {'type': 'boolean'},
              'multiLine': {'type': 'boolean'},
            },
          },
        );

  final ChapterRuleSession Function() session;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<JsonMap> run(JsonMap input) async {
    final current = session();
    final prefs = Prefs();
    final rules = prefs.allChapterSplitRules;
    final action = input['action'];
    final id = input['id'];
    final existing = rules.where((r) => r.id == id).firstOrNull;
    final outline = current.outline;
    void checkCurrent() {
      final latest = session();
      if (!identical(latest.outline, outline) ||
          !identical(latest.web, current.web) ||
          latest.book.id != current.book.id ||
          !current.context.mounted ||
          (existing != null &&
              prefs.allChapterSplitRules
                      .where((r) => r.id == id)
                      .firstOrNull
                      ?.toJson() !=
                  existing.toJson())) {
        throw StateError('Book or rule changed. Review the current contents.');
      }
    }

    if (action == 'list') {
      return {
        'source': outline.source.name,
        'appliedId': outline.rule?.id,
        'rules': [
          for (final rule in rules)
            {
              'id': rule.id,
              'name': rule.name,
              'builtin': rule.isBuiltin,
              if (!rule.isBuiltin) ...{
                'pattern': rule.pattern,
                'caseSensitive': rule.caseSensitive,
                'multiLine': rule.multiLine
              }
            },
        ],
      };
    }
    if (action == 'analyze') {
      final headings =
          await outline.preview(current.web, EpubOutlineSource.headings, null);
      checkCurrent();
      return {
        'originalTopLevelCount': outline.original.length,
        'original': [for (final item in outline.original.take(12)) item.label],
        'headingCount': headings.flat.length,
        'headings': [
          for (final item in headings.flat.take(20))
            {'level': item.level, 'label': item.label}
        ],
      };
    }

    if (!const ['create', 'update', 'delete', 'preview', 'apply']
            .contains(action) ||
        (id != null && existing == null) ||
        (action == 'create' && id != null) ||
        ((action == 'update' || action == 'delete') &&
            existing?.isBuiltin != false)) {
      throw const FormatException('Unknown action or invalid rule ID.');
    }
    final saving = action == 'create' || action == 'update';
    final deleting = action == 'delete';
    final restore = deleting && outline.rule?.id == id;
    final source = restore
        ? EpubOutlineSource.original
        : saving || deleting
            ? EpubOutlineSource.rule
            : EpubOutlineSource.values
                .byName(input['source'] as String? ?? 'rule');
    ChapterSplitRule? rule = existing;
    if (saving || (action == 'preview' && input['pattern'] != null)) {
      rule = ChapterSplitRule.draft(
        id: existing?.id ?? 'custom_${DateTime.now().microsecondsSinceEpoch}',
        name: input['name'] as String? ?? existing?.name ?? '',
        pattern: input['pattern'] as String? ?? existing?.pattern ?? '',
        samples: existing?.samples ?? const ['Chapter 1: Beginning'],
        caseSensitive:
            input['caseSensitive'] as bool? ?? existing?.caseSensitive ?? false,
        multiLine: input['multiLine'] as bool? ?? existing?.multiLine ?? true,
      );
      if ((saving && rule.name.isEmpty) || rule.matchesEmptyText) {
        throw const FormatException(
            'Supply a rule name and a non-empty chapter pattern.');
      }
    }
    if (source != EpubOutlineSource.rule && !restore && rule != null) {
      throw const FormatException('Choose only one rule or outline source.');
    }
    if (source == EpubOutlineSource.rule && rule == null) {
      throw const FormatException('Select a rule or an outline source.');
    }
    if (action == 'apply' && input['pattern'] != null) {
      throw const FormatException('Save the draft before applying by ID.');
    }
    final preview = deleting && !restore
        ? null
        : await outline.preview(current.web, source, rule);
    checkCurrent();
    final comparison = preview == null ? null : OutlineComparison(preview);
    if (action == 'preview') {
      const limit = 20;
      final diff = comparison!;
      return {
        'bookId': current.book.id,
        'source': source.name,
        'matches': diff.matches.length,
        'entries': diff.matches.take(limit).toList(),
        'unmatchedOriginalTitles': diff.missing.length,
        'unmatchedExamples': diff.missing.take(limit).toList(),
        'repeatedSiblingTitles': diff.duplicates.length,
        'repeatedExamples': diff.duplicates.take(limit).toList(),
        'truncated': [diff.matches, diff.missing, diff.duplicates]
            .any((rows) => rows.length > limit),
      };
    }
    final empty = !deleting &&
        source != EpubOutlineSource.original &&
        comparison!.matches.isEmpty;
    final l = L10n.of(current.context);
    final verb = deleting
        ? l.commonDelete
        : saving
            ? l.commonSave
            : l.commonApply;
    final target = switch (source) {
      EpubOutlineSource.original => l.epubOutlineOriginal,
      EpubOutlineSource.supplement => l.epubOutlineSupplement,
      EpubOutlineSource.headings => l.epubOutlineHeadings,
      EpubOutlineSource.rule => rule!.name,
    };
    final confirmed = await showDialog<bool>(
      context: current.context,
      builder: (context) => AlertDialog(
        title: Text(deleting
            ? l.deleteCustomRule
            : saving
                ? (existing == null ? l.newCustomRule : l.editCustomRule)
                : l.epubOutline),
        scrollable: true,
        content: Text([
          current.book.title,
          if (existing != null && saving) existing.name,
          if (deleting) ...[
            rule!.name,
            if (restore)
              l.epubOutlineRestoreDelete
            else ...[
              l.removeRule(rule.name),
              l.chapterRuleDeleteImpact,
            ],
          ] else ...[
            target,
            if (source == EpubOutlineSource.rule) ...[
              rule!.pattern,
              if (rule.caseSensitive) l.caseSensitive,
              if (rule.multiLine) l.multiLine,
            ],
            if (saving) l.chapterRuleShared,
            if (empty) l.toolChapterEmpty,
            for (final (label, rows) in [
              (l.txtOutlinePreview, comparison!.matches),
              (l.toolChapterMissing, comparison.missing),
              (l.toolChapterDuplicates, comparison.duplicates),
            ]) ...[
              '$label · ${rows.length}',
              ...rows.take(20),
              if (rows.length > 20) '…',
            ],
          ],
        ].join('\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.commonCancel)),
          TextButton(
              onPressed: empty ? null : () => Navigator.pop(context, true),
              child: Text(verb)),
        ],
      ),
    );
    if (confirmed != true || empty) return {'cancelled': true};
    checkCurrent();
    if (saving) {
      prefs.saveCustomChapterSplitRule(rule!);
    } else {
      if (!deleting || restore) await preview!.apply(current.book);
      if (deleting) prefs.deleteCustomChapterSplitRule(existing!.id);
    }
    return {
      'action': action,
      if (rule != null) 'id': rule.id,
      if (restore) 'restoredOriginal': true
    };
  }
}

final chapterRuleToolDefinition = AiToolDefinition(
  id: 'chapter_rule',
  displayNameBuilder: (l) => l.aiToolChapterRuleName,
  descriptionBuilder: (l) => l.aiToolChapterRuleDesc,
  agentDescription:
      'Analyze EPUB headings, preview and manage chapter rules with user confirmation.',
  build: (context) => ChapterRuleTool(() {
    context.checkBook();
    final player = epubPlayerKey.currentState;
    final outline = player?.epubOutline;
    if (player == null ||
        outline == null ||
        player.book.id != context.sources?.bookId ||
        !context.permits('chapter_rule')) {
      throw StateError('Open the original EPUB and enable chapter rules.');
    }
    return (
      book: player.book,
      outline: outline,
      web: player.webViewController,
      context: player.context
    );
  }).tool,
);
