import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/reading_page.dart' show epubPlayerKey;
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ReadingGuidePanel extends ConsumerStatefulWidget {
  const ReadingGuidePanel(
      {super.key,
      required this.book,
      required this.locator,
      required this.busy,
      this.selection,
      this.retellFocus,
      this.onEdit,
      required this.onAsk,
      required this.onReset});
  final Book book;
  final String locator;
  final bool busy;
  final AiReadingQuoteContext? selection;
  final FocusNode? retellFocus;
  final VoidCallback? onEdit;
  final ValueChanged<GuideRequest> onAsk;
  final VoidCallback onReset;

  @override
  ConsumerState<ReadingGuidePanel> createState() => _ReadingGuidePanelState();
}

class _ReadingGuidePanelState extends ConsumerState<ReadingGuidePanel>
    with AutomaticKeepAliveClientMixin {
  late ReadingTask _task = widget.selection == null &&
          (widget.locator.isEmpty || widget.book.readingPercentage == 0)
      ? ReadingTask.plan
      : ReadingTask.explain;
  late PassageScope _range =
      widget.selection == null ? PassageScope.read : PassageScope.chapter;
  bool get _reading => _task != ReadingTask.retell && _task != ReadingTask.plan;
  PassageScope get _scope =>
      _task == ReadingTask.plan ? PassageScope.whole : _range;
  late Future<GuideMaterial> _material = _load();
  final _drafts = {
    for (final t in ReadingTask.values) t: TextEditingController()
  };
  int? _focused;
  bool _saving = false;
  bool _saved = false;
  bool _failed = false;
  bool get _locked => widget.busy || _saving;
  @override
  bool get wantKeepAlive => true;

  Future<GuideMaterial> _load() =>
      loadGuide(widget.book, widget.locator, _scope,
          selection: widget.selection?.selectedText);

  @override
  void dispose() {
    for (final c in _drafts.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _switch({ReadingTask? task, PassageScope? range, int? focus}) {
    final old = _scope;
    widget.onReset();
    setState(() {
      _task = task ?? _task;
      _range = range ?? _range;
      if (_scope != old) {
        _focused = null;
        _material = _load();
      } else if (focus != null) {
        _focused = focus == _focused ? null : focus;
      }
      _saved = _failed = false;
    });
  }

  Future<void> _save(BookPassage p, BookNote? note) async {
    if (_locked) return;
    final draft = _drafts[ReadingTask.retell]!.text;
    setState(() {
      _saving = true;
      _failed = false;
    });
    try {
      final saved = await saveRetelling(widget.book, p, note, draft,
          selection: widget.selection);
      if (!mounted) return;
      ref.invalidate(bookNotesControllerProvider(widget.book));
      final player = epubPlayerKey.currentState;
      if (player?.book.id == widget.book.id) player?.addAnnotation(saved);
      _saved = true;
      _material = _load();
    } catch (_) {
      _failed = true;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l = L10n.of(context);
    final style = Theme.of(context).textTheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(spacing: 6, children: [
        for (final (task, label) in [
          if (widget.selection == null) (ReadingTask.plan, l.guidePlan),
          (
            ReadingTask.explain,
            widget.selection == null ? l.guideResume : l.guideSelection
          ),
          (ReadingTask.retell, l.guideReflect)
        ])
          ChoiceChip(
              label: Text(label),
              selected: task == ReadingTask.explain ? _reading : _task == task,
              showCheckmark: false,
              onSelected: _locked
                  ? null
                  : (_) {
                      if (_task != task) _switch(task: task);
                    }),
      ]),
      const SizedBox(height: 8),
      if (widget.selection != null)
        Text(l.guideSelectionHint, style: style.bodySmall)
      else if (_task == ReadingTask.plan) ...[
        Text(l.guidePlanLocal, style: style.bodyLarge),
        const SizedBox(height: 6),
        Text(l.guidePlanScope, style: style.bodySmall),
      ] else ...[
        Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final scope in [PassageScope.read, PassageScope.chapter])
                TextButton.icon(
                    onPressed: _locked
                        ? null
                        : () {
                            if (scope != _scope) _switch(range: scope);
                          },
                    icon: Icon(
                        _scope == scope
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        size: 16),
                    label: Text(scopeName(l, scope, widget.book.isPdf))),
            ]),
        Text(_scope == PassageScope.read ? l.bookReadHint : l.guideChapterWarn,
            style: style.bodySmall),
      ],
      const SizedBox(height: 12),
      FutureBuilder<GuideMaterial>(
          future: _material,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done)
              return const LinearProgressIndicator();
            if (snapshot.hasError)
              return TextButton.icon(
                  onPressed: () => setState(() => _material = _load()),
                  icon: const Icon(Icons.refresh),
                  label: Text(snapshot.error is NoBookText
                      ? l.bookNoText
                      : l.bookIndexError));
            final data = snapshot.data!;
            if (data.passages.isEmpty)
              return Text(widget.selection != null
                  ? l.guideSelectionMissing
                  : _scope == PassageScope.read
                      ? l.bookReadEmpty
                      : l.bookScopeEmpty);
            return _content(data, l);
          })
    ]);
  }

  String _preview(String text) {
    if (_scope != PassageScope.read) return text;
    final runes = text.trim().runes.toList();
    final count = RegExp(r'[一-龥]').hasMatch(text) ? 76 : 135;
    if (runes.length <= count) return text;
    return '…${String.fromCharCodes(runes.skip(runes.length - count))}';
  }

  Widget _content(GuideMaterial data, L10n l) {
    final theme = Theme.of(context);
    final focus = data.notes.keys.where((n) => n.id == _focused).firstOrNull;
    final passages = focus == null ? data.passages : [data.notes[focus]!];
    final anchor = _scope == PassageScope.read ? passages.last : passages.first;
    final draft = _drafts[_task]!;
    final selected = widget.selection?.selectedText ?? focus?.content;
    final templates = Prefs()
        .userPrompts
        .where((p) => p.enabled && p.content.trim().isNotEmpty)
        .toList();
    final (hint, action, prompt) = switch (_task) {
      ReadingTask.plan => (l.guidePlanHint, l.guidePlanAsk, l.guidePlanPrompt),
      ReadingTask.concept => (
          l.guideConceptHint,
          l.guideConcept,
          l.guideConceptPrompt
        ),
      ReadingTask.argument => (
          l.guideArgumentHint,
          l.guideArgument,
          l.guideArgumentPrompt
        ),
      ReadingTask.challenge => (
          l.guideChallengeHint,
          l.guideChallenge,
          l.guideChallengePrompt
        ),
      ReadingTask.explain => (
          l.guideExplainHint,
          l.guideExplainAsk,
          l.guideExplainPrompt
        ),
      ReadingTask.retell => (
          l.guideReflectHint,
          l.guideReflectAsk,
          l.guideReflectPrompt
        ),
    };
    final canSend = !_locked &&
        (_task != ReadingTask.retell || draft.text.trim().isNotEmpty);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (_task == ReadingTask.plan)
        ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(l.guideSample),
            subtitle: Text(passages.map((p) => p.chapter).join(' · '),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            children: [
              for (final p in passages)
                ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(p.chapter),
                    subtitle: Text(p.text,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.menu_book_outlined),
                    onTap: _locked ? null : () => Navigator.pop(context, p))
            ])
      else ...[
        Card.filled(
            margin: EdgeInsets.zero,
            child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          '${selected != null ? l.guideExcerpt : _scope == PassageScope.read ? l.guideBefore : l.guideNear} · ${anchor.chapter}',
                          style: theme.textTheme.titleSmall
                              ?.copyWith(color: theme.colorScheme.primary)),
                      const SizedBox(height: 6),
                      if (_task == ReadingTask.retell)
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: Text(l.bookSources),
                          children: [SelectableText(selected ?? anchor.text)],
                        )
                      else
                        Text(selected ?? _preview(anchor.text),
                            maxLines: 5,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(height: 1.55)),
                      TextButton(
                          onPressed: _locked
                              ? null
                              : () => Navigator.pop(context, anchor),
                          child: Text(l.bookEvidenceOpen)),
                    ]))),
        if (data.notesUnavailable) Text(l.guideNotesUnavailable),
        if (data.notes.isNotEmpty)
          ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(l.guideMarkers),
              subtitle: Text(
                  ReadingQuestion.text(focus ?? data.notes.keys.first)
                          .trim()
                          .isEmpty
                      ? (focus ?? data.notes.keys.first).content
                      : ReadingQuestion.text(focus ?? data.notes.keys.first),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis),
              children: [
                Text(l.guideHint, style: theme.textTheme.bodySmall),
                for (final n in data.notes.keys)
                  ListTile(
                      contentPadding: EdgeInsets.zero,
                      selected: focus?.id == n.id,
                      leading: Icon(ReadingQuestion.isResolved(n)
                          ? Icons.check_circle_outline
                          : ReadingQuestion.isQuestion(n)
                              ? Icons.help_outline
                              : Icons.edit_note),
                      title: Text(
                          ReadingQuestion.text(n).trim().isEmpty
                              ? n.content
                              : ReadingQuestion.text(n),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis),
                      subtitle: Text(n.chapter,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: _locked ? null : () => _switch(focus: n.id)),
              ]),
      ],
      const SizedBox(height: 12),
      if (_reading) ...[
        Wrap(spacing: 6, children: [
          for (final (task, name) in [
            (ReadingTask.explain, l.guidePlain),
            (ReadingTask.concept, l.guideConcept),
            (ReadingTask.argument, l.guideArgument),
            (ReadingTask.challenge, l.guideChallenge)
          ])
            ChoiceChip(
              label: Text(name),
              selected: _task == task,
              showCheckmark: false,
              onSelected: _locked
                  ? null
                  : (value) {
                      if (value) _switch(task: task);
                    },
            ),
          if (templates.isNotEmpty)
            ActionChip(
              avatar: const Icon(Icons.add, size: 17),
              label: Text(l.guideTemplates),
              onPressed: _locked
                  ? null
                  : () async {
                      final value = await showModalBottomSheet<String>(
                        context: context,
                        useSafeArea: true,
                        builder: (ctx) => SafeArea(
                            child: ListView(
                          shrinkWrap: true,
                          padding: const EdgeInsets.all(16),
                          children: [
                            Text(l.guideTemplates,
                                style: theme.textTheme.titleLarge),
                            Text(l.guideTips, style: theme.textTheme.bodySmall),
                            for (final p in templates)
                              ListTile(
                                title: Text(p.name),
                                subtitle: Text(p.content,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis),
                                onTap: () => Navigator.pop(ctx, p.content),
                              )
                          ],
                        )),
                      );
                      if (!mounted || value == null) return;
                      widget.onEdit?.call();
                      setState(() {
                        draft.text = [draft.text.trimRight(), value.trim()]
                            .where((s) => s.isNotEmpty)
                            .join('\n');
                        draft.selection =
                            TextSelection.collapsed(offset: draft.text.length);
                      });
                    },
            ),
        ]),
        const SizedBox(height: 8),
      ],
      if (_task == ReadingTask.retell)
        Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(l.guideFeedbackHint, style: theme.textTheme.bodySmall)),
      TextField(
          key: ValueKey(_task),
          focusNode: _task == ReadingTask.retell ? widget.retellFocus : null,
          controller: draft,
          enabled: !_locked,
          minLines: _task == ReadingTask.retell ? 3 : 1,
          maxLines: 6,
          decoration: InputDecoration(
              hintText: hint, border: const OutlineInputBorder()),
          onChanged: (_) {
            widget.onEdit?.call();
            setState(() {
              _saved = false;
              _failed = false;
            });
          }),
      const SizedBox(height: 10),
      Wrap(spacing: 8, children: [
        FilledButton.icon(
            icon: const Icon(Icons.auto_awesome_outlined, size: 18),
            label: Text(action),
            onPressed: !canSend
                ? null
                : () {
                    final input = draft.text.trim();
                    widget.onAsk((
                      task: _task,
                      scope: _scope,
                      question: input.isEmpty ? prompt : '$prompt\n$input',
                      input: input,
                      passages: passages,
                      highlight: selected
                    ));
                  }),
        if (_task == ReadingTask.retell && !widget.book.isPdf)
          TextButton.icon(
              icon: Icon(_saved ? Icons.check_circle_outline : Icons.edit_note),
              onPressed: canSend && !_saved ? () => _save(anchor, focus) : null,
              label: Text(_saved ? l.guideSaved : l.guideSave)),
      ]),
      if (_failed) Text(l.inlineCompanionSaveFailed),
    ]);
  }
}
