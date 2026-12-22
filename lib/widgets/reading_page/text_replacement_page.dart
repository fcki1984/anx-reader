import 'package:uuid/uuid.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:flutter/material.dart';

class TextReplacementPage extends StatefulWidget {
  const TextReplacementPage(
      {super.key,
      required this.bookKey,
      required this.title,
      required this.chapter,
      this.selection});
  final String bookKey, title;
  final Future<List<String>> Function() chapter;
  final String? selection;

  @override
  State<TextReplacementPage> createState() => _TextReplacementPageState();
}

class _TextReplacementPageState extends State<TextReplacementPage> {
  final rules = TextReplacement.load();

  @override
  void initState() {
    super.initState();
    if (widget.selection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _edit(selection: widget.selection);
      });
    }
  }

  Future<void> _edit({int? index, String? selection}) async {
    final initial = index == null ? null : rules[index];
    final updated = await Navigator.push<Object>(
        context,
        MaterialPageRoute(
            builder: (_) => ReplacementEditor(
                bookKey: widget.bookKey,
                chapter: widget.chapter,
                title: widget.title,
                initial: initial,
                selection: selection)));
    if (!mounted) return;
    if (updated is TextReplacement) {
      if (index == null) {
        rules.add(updated);
      } else {
        rules[index] = updated;
      }
      await _save();
    } else if (index != null && updated == false) {
      rules.removeAt(index);
      await _save();
    }
    if (selection != null && mounted) Navigator.pop(context);
  }

  Future<void> _save() async {
    setState(() {});
    if (!await TextReplacement.save(rules) && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(L10n.of(context).commonFailed)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final indices = [
      for (final (i, r) in rules.indexed)
        if (r.appliesTo(widget.bookKey)) i
    ];
    return Scaffold(
        appBar: AppBar(title: Text(l.cleanupTitle), actions: [
          IconButton(
              onPressed: () => _edit(),
              tooltip: l.cleanupNew,
              icon: const Icon(Icons.add))
        ]),
        body: SafeArea(
            child: Center(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 660),
                    child: ReorderableListView.builder(
                        padding: const EdgeInsets.all(16),
                        header: Padding(
                            padding: const EdgeInsets.only(bottom: 16),
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(widget.title,
                                      style: theme.textTheme.titleLarge,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis),
                                  const SizedBox(height: 10),
                                  Text(l.cleanupAbout,
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(
                                              color: theme.colorScheme
                                                  .onSurfaceVariant)),
                                  if (indices.isEmpty) ...[
                                    const SizedBox(height: 40),
                                    Center(
                                        child: Text(l.cleanupHint,
                                            textAlign: TextAlign.center)),
                                    const SizedBox(height: 16),
                                    Center(
                                        child: FilledButton.icon(
                                            onPressed: () => _edit(),
                                            icon: const Icon(Icons.add),
                                            label: Text(l.cleanupNew))),
                                  ],
                                ])),
                        itemCount: indices.length,
                        buildDefaultDragHandles: false,
                        onReorderItem: (a, b) {
                          if (a == b) return;
                          final current = [for (final i in indices) rules[i]];
                          current.insert(b, current.removeAt(a));
                          for (final (j, i) in indices.indexed) {
                            rules[i] = current[j];
                          }
                          _save();
                        },
                        itemBuilder: (_, i) {
                          final index = indices[i], r = rules[index];
                          return Card(
                              key: ObjectKey(r),
                              clipBehavior: Clip.antiAlias,
                              margin: const EdgeInsets.only(bottom: 10),
                              child: ListTile(
                                contentPadding:
                                    const EdgeInsets.fromLTRB(4, 8, 12, 8),
                                leading: ReorderableDragStartListener(
                                    index: i,
                                    child: const SizedBox(
                                        width: 38,
                                        height: 48,
                                        child: Icon(Icons.drag_handle))),
                                title: Text(r.find,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.titleMedium),
                                subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                          '→ ${r.replacement.isEmpty ? l.cleanupRemoved : r.replacement}',
                                          style: theme.textTheme.bodyLarge
                                              ?.copyWith(
                                                  color: theme
                                                      .colorScheme.primary),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis),
                                      const SizedBox(height: 6),
                                      Text([
                                        r.book == null
                                            ? l.cleanupAll
                                            : l.cleanupThis,
                                        r.translation
                                            ? l.cleanupTranslated
                                            : l.cleanupSource,
                                        if (r.regex) l.cleanupRegex
                                      ].join(' · ')),
                                    ]),
                                onTap: () => _edit(index: index),
                                trailing: Switch(
                                    value: r.enabled,
                                    onChanged: (_) {
                                      rules[index] = r.toggle();
                                      _save();
                                    }),
                              ));
                        })))));
  }
}

class ReplacementEditor extends StatefulWidget {
  const ReplacementEditor(
      {super.key,
      required this.bookKey,
      required this.title,
      required this.chapter,
      this.initial,
      this.draft,
      this.selection});
  final String bookKey, title;
  final Future<List<String>> Function() chapter;
  final TextReplacement? initial;

  /// An AI suggestion is restricted to this book and requires local preview.
  final TextReplacement? draft;
  final String? selection;
  @override
  State<ReplacementEditor> createState() => _ReplacementEditorState();
}

class _ReplacementEditorState extends State<ReplacementEditor> {
  late final proposed = widget.draft ?? widget.initial;
  late final find =
      TextEditingController(text: proposed?.find ?? widget.selection);
  late final value = TextEditingController(text: proposed?.replacement);
  final sample = TextEditingController();
  late bool regex = proposed?.regex ?? false;
  late bool translation = proposed?.translation ?? false;
  late bool global = widget.draft == null &&
      widget.initial != null &&
      widget.initial!.book == null;
  bool busy = false, error = false;
  TextReplacement? previewed;
  int? hits;
  List<(String, String)> examples = [];
  int revision = 0, visibleExamples = 3;

  @override
  void initState() {
    super.initState();
    if (widget.draft != null && !translation) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) check();
      });
    }
  }

  void changed([String? _]) => setState(() {
        revision++;
        visibleExamples = 3;
        error = false;
        previewed = null;
        hits = null;
        examples = [];
      });
  @override
  void dispose() {
    find.dispose();
    value.dispose();
    sample.dispose();
    super.dispose();
  }

  Future<void> check({bool save = false}) async {
    final rev = revision;
    setState(() {
      busy = true;
      error = false;
    });
    final rule = TextReplacement(find.text, value.text,
        id: widget.initial?.id ?? const Uuid().v4(),
        book: global ? null : widget.bookKey,
        regex: regex,
        translation: translation);
    try {
      final input = translation ? [sample.text] : await widget.chapter();
      if (widget.draft != null && input.isEmpty) throw const FormatException();
      final edits = await replaceForDisplay(input, [rule]);
      if (!mounted || revision != rev) return;
      previewed = widget.initial?.enabled == false ? rule.toggle() : rule;
      if (save) {
        Navigator.pop(context, previewed);
        return;
      }
      hits = edits.values.fold<int>(0, (n, v) => n + v.count);
      examples = [
        for (final entry in edits.entries) (input[entry.key], entry.value.text)
      ];
    } catch (_) {
      if (mounted && revision == rev) error = true;
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  Future<void> delete() async {
    final l = L10n.of(context);
    if (await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                      title: Text(l.cleanupDelete),
                      content: Text(widget.initial!.find,
                          maxLines: 4, overflow: TextOverflow.ellipsis),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(l.commonCancel)),
                        FilledButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: Text(l.commonDelete))
                      ],
                    )) ==
            true &&
        mounted) {
      Navigator.pop(context, false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context), colors = theme.colorScheme;
    Widget toggle(
            String a, String b, bool selected, ValueChanged<bool> select) =>
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text(a)),
            ButtonSegment(value: true, label: Text(b))
          ],
          selected: {selected},
          onSelectionChanged: (v) {
            select(v.single);
            changed();
          },
        );
    final canCheck = !busy && find.text.isNotEmpty;
    final reviewing = widget.draft != null;
    final canSave = canCheck && (!reviewing || previewed != null && !error);
    return Scaffold(
        appBar: AppBar(
            title: Text(widget.initial == null ? l.cleanupNew : l.cleanupEdit),
            actions: [
              if (!reviewing && widget.initial != null)
                IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: l.commonDelete,
                    onPressed: busy ? null : delete),
              TextButton(
                  onPressed: !canSave
                      ? null
                      : reviewing
                          ? () => Navigator.pop(context, previewed)
                          : () => check(save: true),
                  child: Text(l.commonSave))
            ]),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 660),
                    child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(widget.title,
                                  style: theme.textTheme.titleMedium,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis),
                              const SizedBox(height: 12),
                              if (reviewing) ...[
                                Text(l.cleanupDraftTitle,
                                    style: theme.textTheme.titleSmall
                                        ?.copyWith(color: colors.primary)),
                                Text(l.cleanupDraftHint),
                                Text(l.toolCleanupReview),
                                if (widget.initial case final old?) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                      [
                                        l.cleanupCurrentRule,
                                        old.translation
                                            ? l.cleanupTranslated
                                            : l.cleanupSource,
                                        if (old.regex) l.cleanupRegex,
                                        if (!old.enabled)
                                          l.settingsAiProviderDisabled,
                                      ].join(' · '),
                                      style: theme.textTheme.labelLarge),
                                  Text(
                                      '${old.find} → ${old.replacement.isEmpty ? l.cleanupRemoved : old.replacement}'),
                                ],
                              ] else
                                toggle(l.cleanupThis, l.cleanupAll, global,
                                    (v) => global = v),
                              const SizedBox(height: 8),
                              toggle(l.cleanupSource, l.cleanupTranslated,
                                  translation, (v) => translation = v),
                              const SizedBox(height: 22),
                              for (final (controller, label) in [
                                (find, l.cleanupFind),
                                (value, l.cleanupValue)
                              ]) ...[
                                TextField(
                                    controller: controller,
                                    maxLines: 3,
                                    minLines: 1,
                                    onChanged: changed,
                                    decoration: InputDecoration(
                                        labelText: label,
                                        border: const OutlineInputBorder())),
                                const SizedBox(height: 14),
                              ],
                              SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(l.cleanupRegex),
                                  subtitle: regex
                                      ? Text(
                                          '${l.cleanupCapture}\n${l.replacementNodeBoundaryHint}')
                                      : null,
                                  value: regex,
                                  onChanged: (v) {
                                    regex = v;
                                    changed();
                                  }),
                              if (translation) ...[
                                const SizedBox(height: 12),
                                TextField(
                                    controller: sample,
                                    minLines: 1,
                                    maxLines: 4,
                                    decoration: InputDecoration(
                                        labelText: l.cleanupTest,
                                        border: const OutlineInputBorder()),
                                    onChanged: changed),
                              ],
                              const SizedBox(height: 10),
                              FilledButton.tonalIcon(
                                  icon: const Icon(Icons.preview_outlined),
                                  label: Text(l.cleanupPreview),
                                  onPressed: canCheck &&
                                          (!translation ||
                                              sample.text.isNotEmpty)
                                      ? check
                                      : null),
                              if (busy) const LinearProgressIndicator(),
                              if (error)
                                Text(l.cleanupError,
                                    style: TextStyle(color: colors.error)),
                              if (hits != null) ...[
                                const SizedBox(height: 16),
                                Text(
                                    '${translation ? l.cleanupSampleHits : l.cleanupHits} · $hits',
                                    style: theme.textTheme.titleSmall),
                                for (final (before, after)
                                    in examples.take(visibleExamples))
                                  Container(
                                      padding: const EdgeInsets.all(14),
                                      margin: const EdgeInsets.only(top: 10),
                                      decoration: BoxDecoration(
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          color: colors.surfaceContainerLow),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            Text(before,
                                                style: theme
                                                    .textTheme.bodyMedium
                                                    ?.copyWith(
                                                        color: colors
                                                            .onSurfaceVariant)),
                                            const Divider(height: 22),
                                            Text(
                                                after.isEmpty
                                                    ? l.cleanupRemoved
                                                    : after,
                                                style: theme.textTheme.bodyLarge
                                                    ?.copyWith(
                                                        color: colors.primary,
                                                        fontWeight:
                                                            FontWeight.w600)),
                                          ])),
                                if (visibleExamples < examples.length)
                                  TextButton(
                                      onPressed: () =>
                                          setState(() => visibleExamples += 10),
                                      child: Text(
                                          '${l.more} · ${examples.length - visibleExamples}')),
                              ],
                              const SizedBox(height: 14),
                              Text(l.cleanupHint,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                      color: colors.onSurfaceVariant))
                            ]))))));
  }
}
