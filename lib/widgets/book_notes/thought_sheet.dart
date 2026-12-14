import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/widgets/ai/reading_memory_dialog.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

Future<void> showThoughts(
    BuildContext context, Book book, AiReadingQuoteContext quote,
    {Set<String> anchors = const {},
    bool write = false,
    ValueChanged<AiReadingQuoteContext>? expand,
    BookNote? edit}) async {
  final next = await showModalBottomSheet<AiReadingQuoteContext>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      enableDrag: false,
      constraints: const BoxConstraints(maxWidth: 680),
      clipBehavior: Clip.antiAlias,
      builder: (_) => PointerInterceptor(
          child: ReaderPanel(
              child: ThoughtSheet(
                  book: book,
                  quote: quote,
                  anchors: anchors,
                  write: write,
                  edit: edit,
                  allowAI: expand != null))));
  if (next != null && context.mounted) expand?.call(next);
}

class ThoughtSheet extends StatefulWidget {
  const ThoughtSheet(
      {super.key,
      required this.book,
      required this.quote,
      this.anchors = const {},
      this.write = false,
      this.allowAI = false,
      this.edit});
  final Book book;
  final AiReadingQuoteContext quote;
  final Set<String> anchors;
  final bool write;
  final bool allowAI;
  final BookNote? edit;
  @override
  State<ThoughtSheet> createState() => _ThoughtSheetState();
}

class _ThoughtSheetState extends State<ThoughtSheet> {
  final input = TextEditingController();
  final focus = FocusNode();
  final scroll = ScrollController();
  List<BookNote>? notes;
  Map<int?, ThoughtConflict> pending = {};
  BookNote? editing, reply;
  bool busy = false;
  String? error;
  int revision = 0;
  bool scrollToLast = false;
  late final StreamSubscription<int> changes;
  String get cfi => widget.quote.cfi!;
  late final anchors = {cfi, ...widget.anchors};
  late final draftKey =
      'localThoughtDraft.${sha256.convert(utf8.encode(jsonEncode([
        widget.book.md5,
        widget.book.id,
        widget.book.filePath,
        cfi
      ])))}';

  @override
  void initState() {
    super.initState();
    changes = bookNoteDao.changesFor(widget.book.id).listen((_) => load());
    restoreDraft();
    load(last: true);

    if (widget.write) focus.requestFocus();
  }

  void restoreDraft() {
    editing = null;
    reply = null;
    input.text = Prefs().prefs.getString(draftKey) ?? '';
  }

  @override
  void dispose() {
    changes.cancel();
    input.dispose();
    focus.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> load({bool last = false}) async {
    scrollToLast |= last;
    final token = ++revision;
    try {
      final rows = await bookNoteDao.selectBookNotesByBookId(widget.book.id,
          includeThoughts: true);
      final reviews = await bookNoteDao.thoughtReviews(bookId: widget.book.id);
      if (!mounted || token != revision) return;
      pending = {for (final review in reviews) review.note.id: review};
      if (notes == null &&
          widget.edit != null &&
          !pending.containsKey(widget.edit!.id)) {
        start(widget.edit!, edit: true);
      }
      final data =
          rows.where((n) => n.hasThought && anchors.contains(n.cfi)).toList()
            ..sort((a, b) {
              final time = (a.createTime ?? a.updateTime)
                  .compareTo(b.createTime ?? b.updateTime);
              return time != 0 ? time : a.type.compareTo(b.type);
            });
      setState(() => notes = data);
      if (scrollToLast) {
        scrollToLast = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && scroll.hasClients) {
            scroll.jumpTo(scroll.position.maxScrollExtent);
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => error = L10n.of(context).inlineCompanionSaveFailed);
      }
    }
  }

  void start(BookNote note, {required bool edit}) {
    if (edit) {
      editing = note;
      reply = null;
      input.text =
          Prefs().prefs.getString(editKey(note)) ?? ReadingQuestion.text(note);
    } else {
      restoreDraft();
      reply = note;
    }
    focus.requestFocus();
  }

  String editKey(BookNote note) =>
      '$draftKey.${note.thoughtId ?? note.id}.${sha256.convert(utf8.encode(note.readerNote ?? ""))}';

  void draft(String value) {
    final key = editing == null ? draftKey : editKey(editing!);
    if (value.isEmpty) {
      Prefs().prefs.remove(key);
    } else {
      Prefs().prefs.setString(key, value);
    }
  }

  Future<void> save({BookNote? remove}) async {
    if (busy) return;
    final l = L10n.of(context);
    final text = input.text.trim();
    if (remove == null && text.isEmpty) return;
    final original = remove ?? editing;
    if (remove != null) {
      final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) =>
              AlertDialog(content: Text(l.thoughtDelete), actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(l.commonCancel)),
                TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(l.commonDelete))
              ]));
      if (!mounted || yes != true) return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (original == null) {
        await bookNoteDao.addThought(
            bookId: widget.book.id,
            cfi: cfi,
            chapter: widget.quote.chapterTitle ?? '',
            content: widget.quote.selectedText!,
            text: text,
            replyTo: reply?.thoughtId);
      } else {
        await bookNoteDao.changeThought(original,
            remove == null ? ReadingQuestion.withText(original, text) : null);
      }
      if (original != null) await Prefs().prefs.remove(editKey(original));
      if (remove == null && original == null) {
        await Prefs().prefs.remove(draftKey);
      }
      if (!mounted) return;
      if (remove == null || remove.id == editing?.id) restoreDraft();
      if (remove != null && remove.id == reply?.id) reply = null;
      await load(last: original == null);
    } catch (e) {
      if (!mounted) return;
      if (e is StateError && remove == null) {
        // Preserve the text as a new entry instead of overwriting a synced edit.
        editing = null;
        final previous = Prefs().prefs.getString(draftKey) ?? '';
        if (previous.isNotEmpty) input.text = '$previous\n\n${input.text}';
        draft(input.text);
      }
      error = e is PendingThoughtReview
          ? l.thoughtReviewFirst
          : e is StateError
              ? l.thoughtConflict
              : l.inlineCompanionSaveFailed;
      await load();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> toggleQuestion(BookNote note) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (ReadingQuestion.isQuestion(note)) {
        await ReadingQuestion.resolve(note, !ReadingQuestion.isResolved(note));
      } else {
        await ReadingQuestion.mark(note);
      }
      await load();
    } catch (_) {
      if (mounted) {
        setState(() => error = L10n.of(context).inlineCompanionSaveFailed);
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget original(String text, int lines) {
    final colors = Theme.of(context).colorScheme;
    final label = L10n.of(context).thoughtOriginal;
    return Semantics(
        button: true,
        label: label,
        child: InkWell(
            onTap: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                    title: Row(children: [
                      Expanded(child: Text(label)),
                      const CloseButton(),
                    ]),
                    content: SingleChildScrollView(
                        child: SelectableText(text,
                            style: Theme.of(context)
                                .textTheme
                                .bodyLarge
                                ?.copyWith(height: 1.65))))),
            child: Container(
                padding: const EdgeInsetsDirectional.only(start: 9, end: 4),
                decoration: BoxDecoration(
                    border: BorderDirectional(
                        start: BorderSide(width: 2, color: colors.primary))),
                child: Row(children: [
                  Expanded(
                      child: Text(text,
                          maxLines: lines,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .bodyMedium
                              ?.copyWith(color: colors.onSurfaceVariant))),
                  Icon(Icons.open_in_full,
                      size: 15, color: colors.onSurfaceVariant),
                ]))));
  }

  Widget item(BookNote note, L10n l, ColorScheme colors) {
    final when = (note.createTime ?? note.updateTime).toLocal();
    final parent = note.replyTo == null
        ? null
        : notes!.where((n) => n.thoughtId == note.replyTo).firstOrNull;
    final question = ReadingQuestion.isQuestion(note);
    final title = note.isAiThought
        ? l.thoughtAI
        : !note.isThought
            ? l.thoughtOld
            : l.readerSelf;
    return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(
                child: Text(
                    [
                      title,
                      if (question)
                        ReadingQuestion.isResolved(note)
                            ? l.questionDone
                            : l.questionPending,
                      DateFormat('yyyy-MM-dd HH:mm').format(when)
                    ].join(' · '),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant))),
            if (pending[note.id] case final review?)
              Flexible(
                  child: TextButton.icon(
                      icon: const Icon(Icons.rate_review_outlined, size: 18),
                      label: Text(l.thoughtReview,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      onPressed: busy
                          ? null
                          : () async {
                              await reviewThought(context, review);
                              if (mounted) await load();
                            }))
            else
              PopupMenuButton<String>(
                  enabled: !busy,
                  onSelected: (action) {
                    if (action == 'chat') {
                      Navigator.pop(
                          context,
                          widget.quote.copyWith(
                              selectedText: note.content,
                              cfi: note.cfi,
                              existingNoteId: note.id,
                              chapterTitle: note.chapter,
                              inlineDraft: ReadingQuestion.text(note)));
                      return;
                    }
                    if (action == 'memory') {
                      manageReadingMemory(context, widget.book, note);
                      return;
                    }
                    if (action == 'question') {
                      toggleQuestion(note);
                      return;
                    }
                    if (action == 'delete') {
                      save(remove: note);
                      return;
                    }
                    setState(() => start(note, edit: action == 'edit'));
                  },
                  itemBuilder: (_) => [
                        if (widget.allowAI &&
                            EnvVar.enableAIFeature &&
                            !note.isAiThought &&
                            ReadingQuestion.text(note).isNotEmpty)
                          PopupMenuItem(
                              value: 'chat', child: Text(l.thoughtAsk)),
                        if (widget.allowAI &&
                            EnvVar.enableAIFeature &&
                            ReadingMemory.eligible(widget.book, note))
                          PopupMenuItem(
                              value: 'memory',
                              child: Text(
                                  ReadingMemory.read(widget.book, note) == null
                                      ? l.readerMemoryAdd
                                      : l.readerMemoryManage)),
                        if (note.isThought)
                          PopupMenuItem(
                              value: 'reply', child: Text(l.thoughtReply)),
                        if (!note.isAiThought)
                          PopupMenuItem(
                              value: 'question',
                              child: Text(!question
                                  ? l.readingQuestionRemember
                                  : ReadingQuestion.isResolved(note)
                                      ? l.readingQuestionReopen
                                      : l.readingQuestionResolve)),
                        if (!note.isAiThought)
                          PopupMenuItem(
                              value: 'edit', child: Text(l.commonEdit)),
                        PopupMenuItem(
                            value: 'delete', child: Text(l.commonDelete)),
                      ])
          ]),
          if (note.cfi != cfi) original(note.content, 2),
          if (parent != null)
            Text('↳ ${ReadingQuestion.text(parent)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.primary)),
          SelectableText(
              question
                  ? (ReadingQuestion.text(note).isEmpty
                      ? l.readingQuestionSaved
                      : ReadingQuestion.text(note))
                  : note.readerNote!,
              style: Theme.of(context)
                  .textTheme
                  .bodyLarge
                  ?.copyWith(height: 1.55)),
        ]));
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final list = notes;
    return LayoutBuilder(builder: (context, constraints) {
      final line = MediaQuery.textScalerOf(context).scale(16);
      final compact = constraints.maxHeight < 150 + 6 * line;
      final composing = editing != null || reply != null;
      final keyboardOnly = constraints.maxHeight <
          108 +
              (composing ? 56 : 0) +
              (error == null ? 0 : 3 * line) +
              2 * line;
      return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
          child: Column(children: [
            if (!keyboardOnly)
              Row(children: [
                Expanded(
                    child: Text('${l.thoughts} · ${list?.length ?? 0}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium)),
                if (!compact && constraints.maxWidth >= 400)
                  Flexible(
                      child: Text(l.thoughtPrivate,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall)),
                if (widget.allowAI && EnvVar.enableAIFeature)
                  Flexible(
                      child: TextButton.icon(
                          icon:
                              const Icon(Icons.auto_awesome_outlined, size: 17),
                          label: Text(l.thoughtAsk,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          onPressed: busy
                              ? null
                              : () {
                                  focus.unfocus();
                                  Navigator.pop(
                                      context,
                                      widget.quote.copyWith(
                                          inlineDraft: input.text.trim()));
                                })),
                const CloseButton()
              ]),
            if (!compact) original(widget.quote.selectedText!, 1),
            Expanded(
                child: list == null
                    ? const Center(child: CircularProgressIndicator())
                    : list.isEmpty
                        ? Center(
                            child: Text(l.thoughtHint,
                                style:
                                    TextStyle(color: colors.onSurfaceVariant)))
                        : ListView.separated(
                            controller: scroll,
                            itemCount: list.length,
                            padding: EdgeInsets.zero,
                            itemBuilder: (_, i) => item(list[i], l, colors),
                            separatorBuilder: (_, i) =>
                                const Divider(height: 1))),
            if (error != null && !keyboardOnly)
              Text(error!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: colors.error)),
            if (composing && !keyboardOnly)
              Row(children: [
                Expanded(
                    child: Text(
                        '${editing != null ? l.commonEdit : l.thoughtReply} · ${(editing ?? reply)?.readerNote}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis)),
                TextButton(
                    onPressed: busy ? null : () => setState(restoreDraft),
                    child: Text(l.commonCancel))
              ]),
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              if (keyboardOnly)
                IconButton(
                    tooltip:
                        MaterialLocalizations.of(context).backButtonTooltip,
                    icon: const Icon(Icons.keyboard_hide_outlined),
                    onPressed: focus.unfocus),
              Expanded(
                  child: TextField(
                      controller: input,
                      focusNode: focus,
                      readOnly: busy,
                      minLines: 1,
                      maxLines: compact || keyboardOnly ? 1 : 3,
                      keyboardType: TextInputType.multiline,
                      textInputAction: TextInputAction.newline,
                      onChanged: draft,
                      decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          hintText: list?.isNotEmpty == true
                              ? l.thoughtAppend
                              : l.thoughtWrite,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide.none)))),
              const SizedBox(width: 8),
              ValueListenableBuilder(
                  valueListenable: input,
                  builder: (_, value, child) => FilledButton(
                      onPressed: busy || value.text.trim().isEmpty
                          ? null
                          : () => save(),
                      child: line > 21
                          ? Icon(Icons.check, semanticLabel: l.commonSave)
                          : Text(l.commonSave))),
            ])
          ]));
    });
  }
}
