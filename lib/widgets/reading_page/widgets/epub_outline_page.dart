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

  Future<void> _addRule() async {
    final rule = await Navigator.of(context).push<ChapterSplitRule>(
        MaterialPageRoute(builder: (_) => const ChapterSplitRuleEditorPage()));
    if (rule == null || !mounted) return;
    Prefs().saveCustomChapterSplitRule(rule);
    await _select(EpubOutlineSource.rule, rule: rule);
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
      _rule.id: _rule,
    };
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
              final item = entries[index - 1];
              return ListTile(
                contentPadding: EdgeInsetsDirectional.only(
                    start: 16.0 * (item.level - 1).clamp(0, 6)),
                title: Text(item.label,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: item.subitems.isEmpty
                        ? null
                        : theme.textTheme.titleMedium),
              );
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
                      ChoiceChip(
                          label: Text(switch (source) {
                            EpubOutlineSource.original => l.epubOutlineOriginal,
                            EpubOutlineSource.headings => l.epubOutlineHeadings,
                            EpubOutlineSource.rule => l.epubOutlineRule,
                          }),
                          selected: source == _source,
                          onSelected: _saving ? null : (_) => _select(source)),
                  ]),
                  if (_source == EpubOutlineSource.rule)
                    Row(children: [
                      Expanded(
                          child: DropdownButton<String>(
                        isExpanded: true,
                        value: _rule.id,
                        items: [
                          for (final rule in rules.values)
                            DropdownMenuItem(
                                value: rule.id,
                                child: Text(chapterRuleName(l, rule),
                                    overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: _saving
                            ? null
                            : (id) => _select(_source, rule: rules[id]),
                      )),
                      IconButton(
                          onPressed: _saving ? null : _addRule,
                          tooltip: l.addCustomRule,
                          icon: const Icon(Icons.add)),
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
