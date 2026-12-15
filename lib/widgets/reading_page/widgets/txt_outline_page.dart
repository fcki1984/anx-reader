import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/page/settings_page/subpage/chapter_split_rules_page.dart';
import 'package:anx_reader/service/convert_to_epub/txt/txt_outline.dart';
import 'package:flutter/material.dart';

Future<void> showTxtOutline(
        BuildContext context, Book book, TxtOutline outline) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => _TxtOutlinePage(book: book, outline: outline)));

class _TxtOutlinePage extends StatefulWidget {
  const _TxtOutlinePage({required this.book, required this.outline});
  final Book book;
  final TxtOutline outline;

  @override
  State<_TxtOutlinePage> createState() => _TxtOutlinePageState();
}

class _TxtOutlinePageState extends State<_TxtOutlinePage> {
  late TxtOutline? _preview = widget.outline;
  late bool _follow = widget.outline.followGlobal;
  late ChapterSplitRule _local = widget.outline.rule;
  final _scroll = ScrollController();
  int _revision = 0;
  bool _failed = false;
  bool _saving = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _select(ChapterSplitRule? rule) async {
    final revision = ++_revision;
    setState(() {
      _follow = rule == null;
      if (rule != null) _local = rule;
      _failed = false;
      _preview = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    TxtOutline? next;
    try {
      next = await widget.outline.preview(widget.book, rule);
    } catch (_) {
      // Invalid or unavailable files keep their current contents.
    }
    if (!mounted || revision != _revision) return;
    setState(() {
      _preview = next;
      _failed = next == null;
    });
  }

  Future<void> _addRule() async {
    final rule = await Navigator.of(context).push<ChapterSplitRule>(
        MaterialPageRoute(builder: (_) => const ChapterSplitRuleEditorPage()));
    if (rule == null || !mounted) return;
    Prefs().saveCustomChapterSplitRule(rule);
    await _select(rule);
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

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final preview = _preview;
    final rules = Prefs().allChapterSplitRules;
    final canApply =
        !_saving && preview != null && (_follow || preview.matched);

    return Scaffold(
      appBar: AppBar(
        title: Text(l.txtOutline),
        actions: [
          TextButton(
              onPressed: canApply ? _apply : null, child: Text(l.commonApply)),
        ],
      ),
      body: SafeArea(
        child: ListView.builder(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            itemCount: 1 + (preview?.items.length ?? 0),
            itemBuilder: (context, index) {
              if (index > 0) {
                final entry = preview!.items[index - 1];
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  title: Text(entry.label,
                      maxLines: 3, overflow: TextOverflow.ellipsis),
                  trailing:
                      Text(entry.percentage, style: theme.textTheme.bodySmall),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(widget.book.title,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 6),
                  Text(l.txtOutlineHelp, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 12),
                  RadioGroup<bool>(
                    groupValue: _follow,
                    onChanged: (value) {
                      if (!_saving && value != _follow) {
                        _select(value == true ? null : _local);
                      }
                    },
                    child: Column(children: [
                      RadioListTile<bool>(
                        contentPadding: EdgeInsets.zero,
                        value: true,
                        title: Text(l.txtOutlineFollow),
                        subtitle: Text(
                            chapterRuleName(l, Prefs().activeChapterSplitRule)),
                      ),
                      RadioListTile<bool>(
                        contentPadding: EdgeInsets.zero,
                        value: false,
                        title: Text(l.txtOutlineBook),
                      ),
                    ]),
                  ),
                  if (!_follow)
                    Row(children: [
                      Expanded(
                          child: DropdownButtonFormField<String>(
                        key: ValueKey(_local.id),
                        isExpanded: true,
                        decoration:
                            const InputDecoration(border: OutlineInputBorder()),
                        initialValue: _local.id,
                        items: [
                          for (final rule in rules)
                            DropdownMenuItem(
                              value: rule.id,
                              enabled: rule.evaluateSamples().isValid,
                              child: Text(chapterRuleName(l, rule),
                                  overflow: TextOverflow.ellipsis),
                            )
                        ],
                        onChanged: _saving
                            ? null
                            : (id) {
                                if (id != null && id != _local.id) {
                                  _select(rules.firstWhere((r) => r.id == id));
                                }
                              },
                      )),
                      IconButton(
                        tooltip: l.addCustomRule,
                        onPressed: _saving ? null : _addRule,
                        icon: const Icon(Icons.add),
                      ),
                    ]),
                  const SizedBox(height: 16),
                  const Divider(),
                  Text(
                    preview == null
                        ? l.txtOutlinePreview
                        : '${l.txtOutlinePreview} · ${preview.items.length}',
                    style: theme.textTheme.titleMedium
                        ?.copyWith(color: theme.colorScheme.primary),
                  ),
                  const SizedBox(height: 10),
                  if (_failed)
                    Text(l.txtOutlineError,
                        style: TextStyle(color: theme.colorScheme.error))
                  else if (preview == null)
                    const LinearProgressIndicator()
                  else if (!preview.matched)
                    Text(l.txtOutlineEmpty),
                ],
              );
            }),
      ),
    );
  }
}
