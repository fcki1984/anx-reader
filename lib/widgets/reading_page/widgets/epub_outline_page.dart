import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/settings_page/subpage/chapter_split_rules_page.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:flutter/material.dart';

Future<void> showEpubOutline(BuildContext context, Book book,
        EpubOutline outline, EpubWebViewController web) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => _OutlinePage(book, outline, web)));

class _OutlinePage extends StatefulWidget {
  const _OutlinePage(this.book, this.outline, this.web);
  final Book book;
  final EpubOutline outline;
  final EpubWebViewController web;

  @override
  State<_OutlinePage> createState() => _OutlineState();
}

Iterable<TocItem> _flatten(List<TocItem> entries) sync* {
  for (final item in entries) {
    yield item;
    yield* _flatten(item.subitems);
  }
}

class _OutlineState extends State<_OutlinePage> {
  late EpubOutline? _preview = widget.outline;
  late EpubOutlineSource _source = widget.outline.source;
  late ChapterSplitRule _rule =
      widget.outline.rule ?? Prefs().activeChapterSplitRule;
  late final _original = _flatten(widget.outline.original).toList();
  late EpubOutline _applied = widget.outline;
  bool _saving = false;
  bool _failed = false;
  int _revision = 0;

  Future<void> _select(EpubOutlineSource source,
      {ChapterSplitRule? rule}) async {
    final revision = ++_revision;
    setState(() {
      _source = source;
      if (rule != null) _rule = rule;
      _failed = false;
      _preview = null;
    });
    try {
      final result = await widget.outline.preview(widget.web, source, _rule);
      if (mounted && revision == _revision) setState(() => _preview = result);
    } catch (_) {
      if (mounted && revision == _revision) setState(() => _failed = true);
    }
  }

  Future<void> _apply() async {
    setState(() => _saving = true);
    try {
      await _preview!.apply(widget.book);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).txtOutlineError)));
    }
  }

  Future<void> _editRule([ChapterSplitRule? existing]) async {
    final rule =
        await Navigator.of(context).push<ChapterSplitRule>(MaterialPageRoute(
            builder: (_) => ChapterSplitRuleEditorPage(
                  rule: existing,
                  preview: _previewDraft,
                )));
    if (rule == null || !mounted) return;
    Prefs().saveCustomChapterSplitRule(rule);
    await _select(EpubOutlineSource.rule, rule: rule);
  }

  Future<void> _deleteRule() async {
    final l = L10n.of(context);
    final restore = _applied.rule?.id == _rule.id;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.deleteCustomRule),
        content: Text(restore
            ? l.epubOutlineRestoreDelete
            : '${l.removeRule(_rule.name)}\n\n${l.chapterRuleDeleteImpact}'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.commonCancel)),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.commonDelete)),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _saving = true);
    try {
      if (restore) {
        final native = EpubOutline.original(widget.outline.original);
        await native.apply(widget.book);
        _applied = native;
      }
      Prefs().deleteCustomChapterSplitRule(_rule.id);
      if (!mounted) return;
      ++_revision;
      setState(() {
        _rule = _applied.rule ?? Prefs().activeChapterSplitRule;
        _source = _applied.source;
        _preview = _applied;
        _failed = false;
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.txtOutlineError)));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _previewDraft(
      BuildContext context, ChapterSplitRule rule) async {
    final outline =
        await widget.outline.preview(widget.web, EpubOutlineSource.rule, rule);
    if (!context.mounted) return;
    final l = L10n.of(context);
    await Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (context) => Scaffold(
        appBar: AppBar(
            title: Text('${l.txtOutlinePreview} · ${outline.flat.length}')),
        body: outline.flat.isEmpty
            ? Center(child: Text(l.epubOutlineEmpty))
            : ListView.builder(
                itemCount: outline.flat.length,
                itemBuilder: (_, index) =>
                    _previewRow(context, outline, outline.flat[index])),
      ),
    ));
  }

  Widget _previewRow(BuildContext context, EpubOutline outline, TocItem item) {
    final l = L10n.of(context);
    final ancestors = outline.parentPath(item);
    return ListTile(
      contentPadding: EdgeInsetsDirectional.only(
          start: 16.0 * (item.level - 1).clamp(0, 6), end: 8),
      title: Text(item.label,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: item.subitems.isEmpty
              ? null
              : Theme.of(context).textTheme.titleMedium),
      subtitle: ancestors.isEmpty
          ? null
          : Text(ancestors, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Tooltip(
          message: l.epubOutlinePreviewChapter,
          child: const Icon(Icons.preview_outlined)),
      onTap: () async {
        final options = jsonEncode({
          'maxChars': 800,
          'nextHref': nextChapterHref(outline.items, item.href)
        });
        String text;
        try {
          final result = await widget.web.callAsyncJavaScript(
              functionBody:
                  'return await getChapterContentByHref(${jsonEncode(item.href)}, $options);');
          text = (result.value as String?)?.trim() ?? '';
        } catch (_) {
          text = l.txtOutlineError;
        }
        if (!context.mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(item.label),
            scrollable: true,
            content: Text(text.isEmpty ? l.epubOutlineNoText : text),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l.commonOk))
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final native = _source == EpubOutlineSource.original;
    final entries = native ? _original : _preview?.flat ?? const <TocItem>[];
    final canApply =
        !_saving && _preview != null && (native || entries.isNotEmpty);
    final rules = {
      for (final item in Prefs().allChapterSplitRules) item.id: item,
    };
    // A book retains its applied copy even after a shared rule is revised.
    // Keep the new version selectable without applying it on open.
    final selectedId = rules[_rule.id]?.toJson() == _rule.toJson()
        ? _rule.id
        : 'applied:${_rule.id}';
    rules[selectedId] = _rule;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.epubOutline),
        actions: [
          TextButton(
              onPressed: canApply ? _apply : null, child: Text(l.commonApply)),
        ],
      ),
      body: SafeArea(
        child: ListView.builder(
          itemCount: entries.length + 1,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          itemBuilder: (_, index) {
            if (index > 0) {
              return _previewRow(
                  context, _preview ?? widget.outline, entries[index - 1]);
            }
            return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(widget.book.title,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 8),
                  Text(l.epubOutlineHelp),
                  const SizedBox(height: 12),
                  Wrap(spacing: 8, children: [
                    for (final source in EpubOutlineSource.values)
                      if (source != EpubOutlineSource.supplement ||
                          _original.isNotEmpty)
                        ChoiceChip(
                            label: Text(switch (source) {
                              EpubOutlineSource.original =>
                                l.epubOutlineOriginal,
                              EpubOutlineSource.headings =>
                                l.epubOutlineHeadings,
                              EpubOutlineSource.supplement =>
                                l.epubOutlineSupplement,
                              EpubOutlineSource.rule => l.epubOutlineRule,
                            }),
                            selected: source == _source,
                            onSelected:
                                _saving ? null : (_) => _select(source)),
                  ]),
                  if (_source == EpubOutlineSource.rule)
                    Row(children: [
                      Expanded(
                          child: DropdownButton<String>(
                        isExpanded: true,
                        value: selectedId,
                        items: [
                          for (final entry in rules.entries)
                            DropdownMenuItem(
                                value: entry.key,
                                child: Text(
                                    entry.key == entry.value.id
                                        ? chapterRuleName(l, entry.value)
                                        : '${chapterRuleName(l, entry.value)} · ${l.currentlyInUse}',
                                    overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: _saving
                            ? null
                            : (id) => _select(_source, rule: rules[id]),
                      )),
                      IconButton(
                          onPressed: _saving ? null : () => _editRule(),
                          tooltip: l.addCustomRule,
                          icon: const Icon(Icons.add)),
                      if (!_rule.isBuiltin) ...[
                        IconButton(
                            onPressed: _saving
                                ? null
                                : () => _editRule(rules[_rule.id] ?? _rule),
                            tooltip: l.commonEdit,
                            icon: const Icon(Icons.edit_outlined)),
                        IconButton(
                            onPressed: _saving ? null : _deleteRule,
                            tooltip: l.commonDelete,
                            icon: const Icon(Icons.delete_outline)),
                      ],
                    ]),
                  const Divider(height: 28),
                  Text(
                      _preview == null
                          ? l.txtOutlinePreview
                          : '${l.txtOutlinePreview} · ${entries.length}',
                      style: theme.textTheme.titleMedium
                          ?.copyWith(color: theme.colorScheme.primary)),
                  const SizedBox(height: 8),
                  if (_failed)
                    Text(l.txtOutlineError,
                        style: TextStyle(color: theme.colorScheme.error))
                  else if (_preview == null)
                    const LinearProgressIndicator()
                  else if (!native && entries.isEmpty)
                    Text(l.epubOutlineEmpty),
                ]);
          },
        ),
      ),
    );
  }
}
