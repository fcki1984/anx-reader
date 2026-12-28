import 'package:anx_reader/widgets/reading_page/reader_desktop.dart';
import 'package:anx_reader/widgets/markdown/message_input.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/widgets/markdown/markdown_input.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/models/thought_thread.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/thought_discussion.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/widgets/book_notes/thought_undo.dart';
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
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

final thoughtReplyProvider = Provider((ref) => _requestThoughtReply);

Future<String> _requestThoughtReply(WidgetRef ref, Book book, BookNote current,
        List<BookNote> discussion, ValueChanged<List<String>> onOmitted) =>
    aiGenerateStream(
      const [],
      useAgent: true,
      ref: ref,
      sources: ChatBookSources(book.id, skillBook: book),
      scenario: AiScenario.inline,
      toolQuery: ReadingQuestion.text(current),
      discussion: true,
      sessionId: 'thought:${book.id}:${current.cfi}',
      runner: CancelableLangchainRunner(),
      prepareChat: (provider, overhead) async => thoughtDiscussion(
        title: book.title,
        target: current,
        posts: discussion,
        onOmitted: onOmitted,
        inputTokens:
            AiContextWindow.forProvider(provider).inputTokens - overhead,
      ),
    ).last;

Future<void> showThoughts(
    BuildContext context, Book book, AiReadingQuoteContext quote,
    {Set<String> anchors = const {},
    bool write = false,
    ReadingSelection? selection,
    bool allowAI = false,
    int? revealPost,
    BookNote? edit}) async {
  final desktop = ReaderDesktop.of(context);
  final sheet = ThoughtSheet(
    key: ValueKey((book.id, quote.cfi, edit?.id, revealPost)),
    book: book,
    quote: quote,
    anchors: anchors,
    write: write,
    selection: selection,
    edit: edit,
    revealPost: revealPost,
    allowAI: allowAI,
  );
  if (desktop != null) {
    desktop.showThought(sheet);
    return;
  }
  await showReaderSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      enableDrag: false,
      constraints: const BoxConstraints(maxWidth: 680),
      clipBehavior: Clip.antiAlias,
      builder: (_) => PointerInterceptor(
          child: ReaderPanel(startExpanded: edit != null, child: sheet)));
}

class ThoughtSheet extends ConsumerStatefulWidget {
  const ThoughtSheet(
      {super.key,
      required this.book,
      required this.quote,
      this.anchors = const {},
      this.write = false,
      this.selection,
      this.allowAI = false,
      this.revealPost,
      this.edit});
  final Book book;
  final AiReadingQuoteContext quote;
  final Set<String> anchors;
  final bool write;
  final ReadingSelection? selection;
  final bool allowAI;
  final int? revealPost;
  final BookNote? edit;
  @override
  ConsumerState<ThoughtSheet> createState() => _ThoughtSheetState();
}

class _ThoughtSheetState extends ConsumerState<ThoughtSheet> {
  final input = MarkdownInputController();
  final focus = FocusNode();
  final scroll = ItemScrollController();
  final positions = ItemPositionsListener.create();
  bool _savingPost = false;
  bool _reloadPending = false;
  int _draftRevision = 0;

  // A save may finish after another sheet starts writing the same draft.
  // Keep only in-flight saves here, never the contents of the draft.
  static final _pendingDraftClears = <String, Object>{};

  List<BookNote>? notes;
  Map<int?, ThoughtConflict> pending = {};
  BookNote? editing, reply;
  NoteReference? reference;

  String get currentKey => editing == null ? composerKey : editKey(editing!);

  NoteReference? loadReference(String key, [NoteReference? fallback]) {
    final raw = Prefs().prefs.getString('$key.reference');
    return raw == null ? fallback : NoteReference.fromJson(raw);
  }

  String _beginDraftWrite() {
    final key = currentKey;
    _draftRevision++;
    _pendingDraftClears.remove(key);
    return key;
  }

  void setReference(NoteReference? next) {
    reference = next;
    final key = '${_beginDraftWrite()}.reference';
    if (next == null && editing?.reference == null) {
      unawaited(Prefs().prefs.remove(key));
    } else {
      unawaited(Prefs().prefs.setString(key, jsonEncode(next)));
    }
  }

  Future<void> clearDraft(String key) async {
    final prefs = Prefs().prefs;
    // Remove both cached values before yielding to a new edit.
    await Future.wait([prefs.remove(key), prefs.remove('$key.reference')]);
  }

  Future<void> chooseReference() async {
    final key = currentKey;
    final selected = await chooseNoteReference(
        context, widget.book, (editing ?? reply)?.cfi ?? cfi);
    if (!mounted || selected == null || key != currentKey) return;
    setState(() => setReference(selected));
  }

  final collapsed = <String>{};
  final waiting = <String>{};
  final failed = <(String?, String?), String>{};
  final omitted = <(String?, String?), List<String>>{};
  bool busy = false;
  bool get canAsk => showInvite && isAiScenarioEnabled(AiScenario.inline);
  bool get showInvite =>
      widget.allowAI &&
      EnvVar.enableAIFeature &&
      !(EnvVar.isAppStore &&
          Prefs().shouldShowHint(HintKey.aiDataSharingConsent));
  static const skipWarning = 'skipThoughtReplyWarning';
  static final mention =
      RegExp(r'(^|\s)@ai(?![a-z0-9_.-])', caseSensitive: false);
  String get composerKey =>
      reply == null ? draftKey : '$draftKey.reply.${reply!.thoughtId}';

  String? error;
  int revision = 0;
  int? revealPost;
  late final StreamSubscription<int> changes;
  late ReadingSelection? selection = widget.selection;
  AiReadingQuoteContext get quote => selection?.quote ?? widget.quote;
  String get cfi => quote.cfi!;
  late Set<String> anchors = {cfi, ...widget.anchors};
  late String draftKey = keyFor(cfi);
  String keyFor(String cfi) =>
      'localThoughtDraft.${sha256.convert(utf8.encode(jsonEncode([
            widget.book.md5,
            widget.book.id,
            widget.book.filePath,
            cfi
          ])))}';

  @override
  void initState() {
    super.initState();
    input.onMarkdownChanged = draft;
    changes = bookNoteDao.changesFor(widget.book.id).listen((_) {
      // A docked discussion is modeless. The notes list and chapter counts
      // can already be visible when a post, reply or sync change arrives.
      if (mounted && ReaderDesktop.of(context) != null) {
        final provider = bookNotesControllerProvider(widget.book);
        if (ref.exists(provider)) {
          unawaited(ref.read(provider.notifier).refresh());
        }
      }
      if (_savingPost) {
        _reloadPending = true;
      } else {
        load();
      }
    });
    restoreDraft();
    load(reveal: widget.edit?.id ?? widget.revealPost);
  }

  // A manual scroll overrides both a pending database write and the later
  // post-layout reveal. Layout changes from the keyboard do not count.
  int _scrollRevision = 0;
  bool _onScroll(ScrollNotification n) {
    if (n.depth == 0 &&
        n.metrics.axis == Axis.vertical &&
        (n is UserScrollNotification ||
            (n is ScrollStartNotification && n.dragDetails != null))) {
      _scrollRevision++;
      revealPost = null;
    }
    return false;
  }

  void changeRange(ReadingSelection value) {
    if (value.quote.cfi != cfi) {
      ReaderDesktop.of(context)?.thoughtRangeChanged();
    }
    final prefs = Prefs().prefs;
    final nextKey = keyFor(value.quote.cfi!);
    final targetDraft = prefs.getString(nextKey);
    // Keep an unrelated draft at the destination intact. In that case the
    // current draft stays under its original key until it is posted.
    if (draftKey != nextKey) {
      if (input.text.isEmpty && reference == null) {
        draftKey = nextKey;
        input.text = targetDraft ?? '';
        reference = loadReference(nextKey);
      } else if (targetDraft == null && loadReference(nextKey) == null) {
        final old = draftKey;
        draftKey = nextKey;
        draft(input.text);
        setReference(reference);
        unawaited(clearDraft(old));
      }
    }
    setState(() {
      selection = value;
      anchors = value.anchors;
      notes = null;
    });
    load();
  }

  void restoreDraft() {
    editing = null;
    reply = null;
    input.text = Prefs().prefs.getString(draftKey) ?? '';
    reference = loadReference(draftKey);
  }

  @override
  void dispose() {
    _clearTarget?.cancel();
    changes.cancel();
    input.dispose();
    focus.dispose();
    super.dispose();
  }

  Future<void> load({int? reveal}) async {
    _reloadPending = false;
    revealPost = reveal ?? revealPost;
    final token = ++revision;
    try {
      final rows = await bookNoteDao.selectBookNotesByBookId(widget.book.id,
          includeThoughts: true, anchors: anchors);
      final reviews = await bookNoteDao.thoughtReviews(bookId: widget.book.id);
      if (!mounted || token != revision) return;
      pending = {for (final review in reviews) review.note.id: review};
      if (notes == null &&
          widget.edit != null &&
          !widget.edit!.isAiThought &&
          !pending.containsKey(widget.edit!.id)) {
        start(widget.edit!, edit: true);
      }
      final data = ThoughtThread.atSelection(rows, anchors);
      setState(() => notes = data);
      // A reply belongs to its own branch, which can be far above the last
      // top-level thought. Resolve its index after concurrent database updates.
      if (revealPost case final id?) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              token != revision ||
              revealPost != id ||
              !scroll.isAttached) {
            return;
          }
          final index = ThoughtThread(data)
              .visible(collapsed)
              .indexWhere((row) => row.post.id == id);
          revealPost = null;
          if (index >= 0 &&
              !positions.itemPositions.value.any((p) =>
                  p.index == index &&
                  p.itemLeadingEdge >= 0 &&
                  p.itemTrailingEdge <= 1)) {
            scroll.jumpTo(index: index, alignment: .12);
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
      editing = null;
      reply = note;
      input.text = Prefs().prefs.getString(composerKey) ?? '';
      collapsed.remove(note.thoughtId);
    }
    reference = loadReference(currentKey, editing?.reference);
    focus.requestFocus();
  }

  String editKey(BookNote note) =>
      '$draftKey.${note.thoughtId ?? note.id}.${sha256.convert(utf8.encode(note.readerNote ?? ""))}';

  void draft(String value) {
    final key = _beginDraftWrite();
    if (value.isEmpty) {
      Prefs().prefs.remove(key);
    } else {
      Prefs().prefs.setString(key, value);
    }
  }

  void detachDraft() {
    final oldKey = editing == null ? composerKey : editKey(editing!);
    final text = input.text;
    final attachment = reference;
    restoreDraft();
    if (text.isEmpty || oldKey == draftKey) return;
    input.text = input.text.isEmpty ? text : '${input.text}\n\n$text';
    draft(input.text);
    if (attachment != null && reference == null) setReference(attachment);
    unawaited(clearDraft(oldKey));
  }

  Widget comparison(L10n l, BookNote original, String text) {
    final label = Theme.of(context).textTheme.labelLarge;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.thoughtBeforeEdit, style: label),
        SelectableText(ReadingQuestion.text(original)),
        if (original.reference case final passage?) NoteReferenceTile(passage),
        const Divider(),
        Text(l.thoughtAfterEdit, style: label),
        SelectableText(text),
        if (reference case final passage?) NoteReferenceTile(passage),
      ],
    );
  }

  Future<void> previewEdit(L10n l, BookNote original) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(l.commonEdit),
          content: comparison(l, original, input.text.trim()),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk))
          ],
        ),
      );

  Future<void> save({BookNote? remove}) async {
    if (busy) return;
    final l = L10n.of(context);
    final submitted = _draftRevision;
    final scrollAtSubmit = _scrollRevision;
    final key = currentKey;
    final text = input.text.trim();
    if (remove == null && text.isEmpty) return;
    final original = remove ?? editing;
    final referenceOnly = remove == null &&
        original != null &&
        text == ReadingQuestion.text(original);
    if (referenceOnly &&
        jsonEncode(reference) == jsonEncode(original.reference)) {
      await clearDraft(key);
      if (mounted && submitted == _draftRevision && key == currentKey) {
        setState(restoreDraft);
      }
      return;
    }
    final current = original == null
        ? null
        : notes?.where((n) => n.id == original.id).firstOrNull;
    final branch = current == null || referenceOnly
        ? <BookNote>[]
        : ThoughtThread(notes!).branch(current).skip(1).toList();
    if ((remove != null || branch.isNotEmpty) &&
        Prefs().prefs.getBool(skipWarning) != true) {
      bool skip = false;
      final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
              builder: (ctx, update) => AlertDialog(
                      scrollable: true,
                      title:
                          Text(remove == null ? l.commonEdit : l.thoughtDelete),
                      content:
                          Column(mainAxisSize: MainAxisSize.min, children: [
                        if (remove == null) ...[
                          comparison(l, original!, text),
                          const Divider(),
                        ],
                        if (branch.isNotEmpty)
                          Text(l.thoughtDismissReplies(branch.length)),
                        CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(l.thoughtHideWarning),
                            value: skip,
                            onChanged: (v) => update(() => skip = v ?? false))
                      ]),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: Text(l.commonCancel)),
                        TextButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: Text(
                                remove == null ? l.commonSave : l.commonDelete))
                      ])));
      if (!mounted || yes != true) return;
      if (skip) unawaited(Prefs().prefs.setBool(skipWarning, true));
    }
    if (!mounted ||
        busy ||
        (remove == null &&
            (key != currentKey || submitted != _draftRevision))) {
      return;
    }
    final clearKey = remove == null ? key : editKey(remove);
    final token = Object();
    _pendingDraftClears[clearKey] = token;
    _savingPost = true;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      int? posted;
      if (original == null) {
        collapsed.remove(reply?.thoughtId);
        final post = await bookNoteDao.addThought(
            bookId: widget.book.id,
            cfi: reply?.cfi ?? cfi,
            chapter: reply?.chapter ?? quote.chapterTitle ?? '',
            content: reply?.content ?? quote.selectedText!,
            text: text,
            reference: reference,
            expectedParent: reply,
            replyTo: reply?.thoughtId);
        posted = post.id;
        if (showInvite && mention.hasMatch(text)) {
          if (canAsk) {
            unawaited(ask(post, l));
          } else if (mounted) {
            unawaited(_showInlineIssue());
          }
        }
      } else {
        final overlay = Overlay.of(context, rootOverlay: true);
        final floor = ThoughtThread(notes ?? const [])
            .visible({})
            .where((row) => row.post.id == original.id)
            .firstOrNull
            ?.number;
        final change = await bookNoteDao.changeThought(original,
            remove == null ? ReadingQuestion.withText(original, text) : null,
            reference: remove == null ? reference : null,
            clearReference: reference == null,
            removeReplies: referenceOnly ? null : branch);
        offerThoughtUndo(overlay, change, floor ?? '–');
      }
      if (_pendingDraftClears[clearKey] == token) {
        await clearDraft(clearKey);
      }
      if (!mounted) return;
      if (remove == null) {
        if (submitted == _draftRevision && key == currentKey) {
          restoreDraft();
        } else if (original != null && key == currentKey) {
          // A newer edit must stay reachable after the old editing key expires.
          detachDraft();
        }
      } else if (remove.id == editing?.id) {
        restoreDraft();
      } else if (remove.id == reply?.id ||
          branch.any((n) => n.id == (reply ?? editing)?.id)) {
        // Keep unfinished text when the reply target disappears with its parent.
        detachDraft();
      }
      await load(reveal: scrollAtSubmit == _scrollRevision ? posted : null);
    } catch (e) {
      if (!mounted) return;
      if (e is StateError && remove == null) {
        // Preserve the text as a new entry instead of overwriting a synced edit.
        detachDraft();
      }
      error = e is PendingThoughtReview
          ? l.thoughtReviewFirst
          : e is StateError
              ? l.thoughtConflict
              : l.inlineCompanionSaveFailed;
      await load();
    } finally {
      if (_pendingDraftClears[clearKey] == token) {
        _pendingDraftClears.remove(clearKey);
      }
      _savingPost = false;
      if (mounted) {
        setState(() => busy = false);
        if (_reloadPending) unawaited(load());
      }
    }
  }

  Future<void> ask(BookNote post, L10n l) async {
    final id = post.thoughtId!;
    if (!canAsk || !waiting.add(id)) return;
    final request = (id, post.readerNote);
    failed.remove(request);
    omitted.remove(request);
    if (mounted) setState(() => error = null);
    var requesting = false;
    try {
      final rows = await bookNoteDao.selectBookNotesByBookId(post.bookId,
          includeThoughts: true, anchors: anchors);
      if (!mounted) return;
      final discussion = ThoughtThread.atSelection(rows, anchors);
      final current = discussion.singleWhere((n) =>
          n.cfi == post.cfi &&
          n.thoughtId == id &&
          n.readerNote == post.readerNote);
      requesting = true;
      final response = await ref.read(thoughtReplyProvider)(
          ref, widget.book, current, discussion, (numbers) {
        if (mounted) setState(() => omitted[request] = numbers);
      });
      final answer = thoughtAnswer(response);
      if (answer.isEmpty) throw const FormatException();
      requesting = false;
      await bookNoteDao.addThought(
          bookId: post.bookId,
          cfi: post.cfi,
          chapter: post.chapter,
          content: post.content,
          text: answer,
          ai: true,
          replyTo: id,
          expectedParent: post);
      if (mounted) await load();
    } catch (e) {
      if (mounted) {
        setState(() {
          failed[request] = requesting
              ? _requestFailure(e, l)
              : e is PendingThoughtReview
                  ? l.thoughtReviewFirst
                  : e is StateError
                      ? l.thoughtConflict
                      : l.inlineCompanionSaveFailed;
        });
      }
    } finally {
      waiting.remove(id);
      if (mounted) setState(() {});
    }
  }

  // Only surface known failure categories. Raw provider exceptions may
  // contain credentials, request data, or model reasoning.
  String _requestFailure(Object error, L10n l) {
    if (error is AiContextTooLong) return l.aiContextTooLong;
    if (error is AiFailure) return error.label(l);
    if (error is FormatException) return l.thoughtFailedEmpty;
    final message = error.toString().toLowerCase();
    if (error is TimeoutException || message.contains('timed out')) {
      return l.aiCatalogTestTimeout;
    }
    if (message.contains('network')) return l.thoughtFailedNetwork;
    if (message.contains('rate limit')) return l.thoughtFailedLimit;
    if (message.contains('unexpected response')) return l.aiCatalogTestFailed;
    return aiScenarioIssue(l, loadAiProviders(), AiScenario.inline) ??
        l.aiServiceNotConfigured;
  }

  Future<void> _showInlineIssue() async {
    await showAiScenarioIssue(context, AiScenario.inline);
    if (mounted) setState(() {});
  }

  void insertMention() {
    if (!mention.hasMatch(input.text)) {
      input.text = '@AI ${input.text}';
      input.selection =
          TextSelection.collapsed(offset: input.value.text.length);
      draft(input.text);
    }
    focus.requestFocus();
  }

  BookNote? _savedNote(BookNote post) {
    final body = ReadingQuestion.text(post);
    final id = post.thoughtId;
    if (id == null) return null;
    final candidates = (notes ?? const <BookNote>[]).where(
        (n) => n.cfi == post.cfi && n.bookId == post.bookId && n != post);
    for (final n in candidates) {
      if (NoteExcerpts.contains(
          NoteExcerpts.validated(n.readerNote, n.excerptSourcesJson),
          id,
          body)) {
        return n;
      }
    }
    // A pre-upgrade note has only its localized text. Never assign one
    // ambiguous paragraph to two identical posts at the same location.
    if (candidates.any((n) =>
        n.isThought &&
        n.isAiThought == post.isAiThought &&
        n.thoughtId != id &&
        ReadingQuestion.text(n) == body)) {
      return null;
    }
    return candidates
        .where((n) =>
            !n.isThought &&
            NoteExcerpts.legacyMatch(n.readerNote ?? '', body,
                ai: post.isAiThought, sourcesJson: n.excerptSourcesJson))
        .singleOrNull;
  }

  String _noteAction(BookNote post, L10n l) {
    if (_savedNote(post) != null) return l.thoughtAsNote;
    final append =
        notes?.any((n) => !n.isThought && n.cfi == post.cfi && n.hasThought) ??
            false;
    return append ? l.thoughtAppendToNote : l.thoughtToNote;
  }

  Future<void> takeNote(BookNote post, L10n l) async {
    try {
      final saved = _savedNote(post) ??
          await editSelectionNote(
              quote.copyWith(
                  selectedText: post.content,
                  cfi: post.cfi,
                  chapterTitle: post.chapter), (note) {
            final saved = NoteExcerpts.append(
                note.readerNote ?? '', note.excerptSourcesJson,
                postId: post.thoughtId!,
                body: ReadingQuestion.text(post),
                label: post.isAiThought ? l.thoughtAI : l.readerSelf);
            note.excerptSourcesJson = saved.sourcesJson;
            return saved.text;
          });
      if (!mounted) return;
      await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
                  title: Text(l.thoughtAsNote),
                  scrollable: true,
                  content: SelectableText(saved.readerNote!),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(l.commonOk))
                  ]));
    } catch (_) {
      if (mounted) setState(() => error = l.inlineCompanionSaveFailed);
    }
  }

  Future<void> showHelp(L10n l, {List<String>? numbers}) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(numbers != null
              ? l.thoughtOmitted
              : widget.allowAI
                  ? l.thoughtHelp
                  : l.thoughtDraft),
          content: Text([
            if (numbers == null) ...[
              l.thoughtDraftHelp,
              if (widget.allowAI) l.thoughtReplyHelp,
            ] else
              numbers.join(', '),
            if (widget.allowAI) l.thoughtEvidenceHelp,
          ].join('\n\n')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk))
          ],
        ),
      );

  Widget original(String text, int lines) {
    final colors = Theme.of(context).colorScheme;
    final l = L10n.of(context);
    return Semantics(
      button: true,
      label: l.thoughtOriginal,
      child: Material(
        color: colors.primaryContainer,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => previewNotePassage(context,
              notePassage(widget.book, cfi, quote.chapterTitle ?? '', text)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Icon(Icons.format_quote_rounded, color: colors.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(text,
                      maxLines: lines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: colors.onSurface,
                          fontSize: 15,
                          height: 1.45))),
              const SizedBox(width: 6),
              Tooltip(
                  message: l.thoughtPassage,
                  child: Icon(Icons.open_in_full,
                      size: 16, color: colors.primary)),
            ]),
          ),
        ),
      ),
    );
  }

  String author(BookNote note, L10n l) => note.isAiThought
      ? l.thoughtAI
      : note.isThought
          ? l.readerSelf
          : l.thoughtOld;

  Widget actions(ThoughtRow row, L10n l, ThoughtThread tree) {
    final note = row.post;
    if (pending[note.id] case final review?) {
      return IconButton(
        tooltip: l.thoughtReview,
        icon: const Icon(Icons.rate_review_outlined),
        onPressed: busy
            ? null
            : () async {
                await reviewThought(context, review, row: row);
                if (mounted) await load();
              },
      );
    }
    return TextFieldTapRegion(
        child: ListenableBuilder(
            listenable: focus,
            builder: (context, _) => PopupMenuButton<String>(
                  requestFocus: focus.hasFocus &&
                          FocusManager.instance.highlightMode ==
                              FocusHighlightMode.touch
                      ? false
                      : null,
                  enabled: !busy,
                  icon: const Icon(Icons.more_horiz),
                  onSelected: (action) {
                    switch (action) {
                      case 'mention':
                        if (!canAsk) {
                          unawaited(_showInlineIssue());
                          return;
                        }
                        setState(() => start(note, edit: false));
                        insertMention();
                      case 'note':
                        takeNote(note, l);
                      case 'delete':
                        save(remove: note);
                      case 'edit':
                        setState(() => start(note, edit: true));
                    }
                  },
                  itemBuilder: (_) {
                    final count = tree.branch(note).length - 1;
                    return [
                      if (showInvite && note.isThought)
                        PopupMenuItem(
                            value: 'mention', child: Text(l.thoughtInviteAI)),
                      if (note.isThought)
                        PopupMenuItem(
                            value: 'note', child: Text(_noteAction(note, l))),
                      if (!note.isAiThought)
                        PopupMenuItem(value: 'edit', child: Text(l.commonEdit)),
                      PopupMenuItem(
                          value: 'delete',
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(l.commonDelete,
                                  style: TextStyle(
                                      color:
                                          Theme.of(context).colorScheme.error)),
                              if (count > 0)
                                Text(l.thoughtDismissReplies(count),
                                    style:
                                        Theme.of(context).textTheme.bodySmall),
                            ],
                          )),
                    ];
                  },
                )));
  }

  Timer? _clearTarget;
  int? _targetId;

  void _showTarget(int index, BookNote target) {
    if (!scroll.isAttached) return;
    _scrollRevision++;
    revealPost = null;
    _clearTarget?.cancel();
    setState(() => _targetId = target.id);
    scroll.jumpTo(index: index, alignment: .08);
    _clearTarget = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _targetId = null);
    });
  }

  double _tailSpace = 8;

  void _toggleBranch(
      int index, String id, int count, int length, double height) {
    final hiding = !collapsed.contains(id);
    final position = positions.itemPositions.value
        .where((p) => p.index == index)
        .firstOrNull;
    _scrollRevision++;
    revealPost = null;
    if (position != null && scroll.isAttached) {
      // Anchor this row before indices below it change. Near the end of the
      // list the viewport would otherwise clamp to the shorter content.
      scroll.jumpTo(index: index, alignment: position.itemLeadingEdge);
      _tailSpace = (1 - position.itemTrailingEdge) * height;
      if (_tailSpace < 8) _tailSpace = 8;
      if (_tailSpace > 8) {
        final last = length + (hiding ? -count : count) - 1;
        void trimSpace() {
          positions.itemPositions.removeListener(trimSpace);
          if (!mounted) return;
          final tail = positions.itemPositions.value
              .where((p) => p.index == last)
              .firstOrNull;
          final gap = ((1 - (tail?.itemTrailingEdge ?? 1)) * height)
              .clamp(8.0, _tailSpace);
          if (gap < _tailSpace) setState(() => _tailSpace = gap);
        }

        // Keep only the actual gap after the remaining rows are laid out.
        positions.itemPositions.addListener(trimSpace);
      }
    }
    setState(() {
      if (hiding) {
        collapsed.add(id);
      } else {
        collapsed.remove(id);
      }
    });
  }

  Widget item(
      double viewportHeight,
      int index,
      List<ThoughtRow> rows,
      Map<BookNote, int> indices,
      L10n l,
      ColorScheme colors,
      ThoughtThread tree) {
    final row = rows[index];
    final note = row.post;
    final when = (note.createTime ?? note.updateTime).toLocal();
    final nested = row.depth != 0;
    final parent = nested ? indices[tree.parentOf(note)] : null;
    final count = nested ? 0 : tree.branch(note).length - 1;
    final id = note.thoughtId;
    final selected = (editing ?? reply)?.id == note.id || _targetId == note.id;
    final body = ReadingQuestion.text(note);
    final quoteColor =
        Color.alphaBlend(colors.primary.withValues(alpha: .07), colors.surface);
    final date = DateFormat(when.year == DateTime.now().year
            ? 'MM-dd HH:mm'
            : 'yyyy-MM-dd HH:mm')
        .format(when);
    return Container(
      margin:
          EdgeInsetsDirectional.only(start: 14, end: 14, top: nested ? 0 : 8),
      decoration: nested
          ? BoxDecoration(
              border: BorderDirectional(
                  start: BorderSide(color: colors.outlineVariant, width: 1.5)))
          : null,
      padding: nested
          ? const EdgeInsetsDirectional.only(start: 12, top: 2, bottom: 2)
          : null,
      child: DecoratedBox(
        key: ValueKey('thought-post-${note.id}'),
        decoration: BoxDecoration(
          color: nested ? quoteColor : colors.surface,
          borderRadius: nested ? BorderRadius.circular(10) : null,
          border: selected
              ? Border.all(color: colors.primary, width: 1.5)
              : !nested && row.floor > 1
                  ? Border(top: BorderSide(color: colors.outlineVariant))
                  : null,
        ),
        child: Padding(
          padding:
              const EdgeInsetsDirectional.only(start: 12, end: 8, bottom: 4),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              CircleAvatar(
                radius: 14,
                backgroundColor:
                    note.isAiThought ? colors.primary : colors.primaryContainer,
                foregroundColor:
                    note.isAiThought ? colors.onPrimary : colors.primary,
                child: Icon(
                    note.isAiThought
                        ? Icons.auto_awesome_outlined
                        : Icons.person_outline,
                    size: 18),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(author(note, l),
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: colors.onSurface)),
              ),
              Expanded(
                  child: Text(nested ? row.number : l.thoughtFloor(row.floor),
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: colors.primary, fontWeight: FontWeight.w600))),
              actions(row, l, tree),
            ]),
            if (ReadingQuestion.isQuestion(note))
              Text(
                  ReadingQuestion.isResolved(note)
                      ? l.questionDone
                      : l.questionPending,
                  style: TextStyle(color: colors.onSurfaceVariant)),
            if (body.isEmpty)
              Text(l.readingQuestionSaved)
            else
              DefaultTextStyle.merge(
                style: TextStyle(
                    fontSize: 17, height: 1.55, color: colors.onSurface),
                child: StyledMarkdown(
                    data: body, fontSize: 17, allowRemoteImages: false),
              ),
            if (note.reference case final passage?) NoteReferenceTile(passage),
            if (waiting.contains(id)) Text(l.aiReplyInProgress),
            if (omitted[(id, note.readerNote)] case final numbers?)
              TextButton(
                style: TextButton.styleFrom(
                    alignment: AlignmentDirectional.centerStart),
                onPressed: () => showHelp(l, numbers: numbers),
                child: Text('${l.thoughtOmitted} · ${numbers.join(', ')}',
                    maxLines: 2, overflow: TextOverflow.ellipsis),
              ),
            if (failed[(id, note.readerNote)] case final reason?)
              Row(children: [
                Expanded(
                    child: Text(reason, style: TextStyle(color: colors.error))),
                if (showInvite &&
                    (reason == l.aiServiceNotConfigured ||
                        reason ==
                            aiScenarioIssue(
                                l, loadAiProviders(), AiScenario.inline)))
                  IconButton(
                      tooltip: l.aiSceneRoutingTitle,
                      onPressed: () async {
                        await showAiScenarioSettings(
                            context, AiScenario.inline);
                        if (mounted) setState(() {});
                      },
                      icon: const Icon(Icons.settings_outlined)),
                if (canAsk &&
                    !pending.containsKey(note.id) &&
                    mention.hasMatch(body))
                  TextButton(
                      onPressed: busy ? null : () => ask(note, l),
                      child: Text(l.commonRetry)),
              ]),
            Row(children: [
              Expanded(
                  flex: 2,
                  child: Row(children: [
                    if (note.isThought && !pending.containsKey(note.id))
                      IconButton(
                        key: ValueKey('thought-reply-$id'),
                        tooltip: l.thoughtReply,
                        icon: const Icon(Icons.reply_rounded),
                        color: colors.primary,
                        onPressed: busy
                            ? null
                            : () => setState(() => start(note, edit: false)),
                      ),
                    if (parent != null && rows[parent].depth == 1)
                      Flexible(
                        flex: 2,
                        child: TextButton(
                          key: ValueKey('thought-target-$id'),
                          onPressed: () =>
                              _showTarget(parent, rows[parent].post),
                          style: TextButton.styleFrom(
                              minimumSize: const Size(0, 30),
                              backgroundColor: colors.primaryContainer,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10)),
                          // Keep the number visible even when the translated
                          // label wraps at large text sizes.
                          child: Text(l.thoughtReplyTo(rows[parent].number),
                              textAlign: TextAlign.center),
                        ),
                      ),
                    if (count > 0 && id != null)
                      Flexible(
                        child: TextButton.icon(
                          key: ValueKey('thought-branch-$id'),
                          icon: Icon(
                              collapsed.contains(id)
                                  ? Icons.expand_more
                                  : Icons.expand_less,
                              size: 18),
                          label: Text(l.thoughtReplyCount(count),
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          style: TextButton.styleFrom(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 4)),
                          onPressed: () => _toggleBranch(
                              index, id, count, rows.length, viewportHeight),
                        ),
                      ),
                  ])),
              Expanded(
                child: Text(date,
                    textAlign: TextAlign.end,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: colors.onSurfaceVariant, fontSize: 12)),
              ),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget composer(L10n l, ColorScheme colors,
      {required ThoughtThread tree,
      required List<ThoughtRow> rows,
      required bool compact,
      required bool keyboardOnly,
      required int maxLines}) {
    final target = editing ?? reply;
    final position = target == null
        ? null
        : rows.where((r) => r.post.id == target.id).firstOrNull;
    final canMention = canAsk && editing == null;
    final edited = tree.posts.where((n) => n.id == editing?.id).firstOrNull;
    final toRemove = edited == null ? 0 : tree.branch(edited).length - 1;
    final hint = reply != null
        ? l.thoughtReplyHint
        : notes?.isNotEmpty == true
            ? l.thoughtAppend
            : l.thoughtWrite;
    return Material(
      color: colors.surfaceContainer,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            12,
            keyboardOnly ? 2 : 8,
            12,
            keyboardOnly || MediaQuery.viewInsetsOf(context).bottom > 0
                ? 2
                : 10),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (error != null && !keyboardOnly)
            Text(error!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.error)),
          if (target != null && !keyboardOnly)
            Row(children: [
              Icon(editing == null ? Icons.reply_rounded : Icons.edit_outlined,
                  color: colors.primary, size: 20),
              const SizedBox(width: 6),
              Expanded(
                  child: Text(
                      editing != null
                          ? l.commonEdit
                          : l.thoughtReplyTo([
                              author(target, l),
                              if (position != null) position.number
                            ].join(' · ')),
                      style: TextStyle(
                          color: colors.primary, fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis)),
              if (editing != null)
                TextButton(
                    onPressed: busy ? null : () => previewEdit(l, target),
                    child: Text(l.thoughtBeforeEdit)),
              IconButton(
                  tooltip: l.commonCancel,
                  icon: const Icon(Icons.close, size: 19),
                  onPressed: busy ? null : () => setState(restoreDraft)),
            ]),
          if (toRemove > 0 && !keyboardOnly)
            ValueListenableBuilder(
              valueListenable: input,
              builder: (_, value, child) =>
                  input.text.trim() == ReadingQuestion.text(edited!)
                      ? const SizedBox.shrink()
                      : Text(l.thoughtDismissReplies(toRemove),
                          style: TextStyle(color: colors.error)),
            ),
          if (reference case final passage?)
            IgnorePointer(
                ignoring: busy,
                child: NoteReferenceTile(passage,
                    onRemove: () => setState(() => setReference(null)))),
          if (canMention && !compact)
            ValueListenableBuilder(
              valueListenable: input,
              builder: (_, value, child) => !mention.hasMatch(input.text)
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: InkWell(
                        onTap: () => showHelp(l),
                        child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Flexible(
                                  child: Text(l.thoughtMentionHint,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                          color: colors.primary,
                                          fontSize: 13))),
                              const SizedBox(width: 4),
                              Icon(Icons.info_outline,
                                  color: colors.primary, size: 16),
                            ]),
                      )),
            ),
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            if (!keyboardOnly && reference == null)
              IconButton(
                  tooltip: l.noteReferenceAdd,
                  icon: const Icon(Icons.add_link_rounded),
                  onPressed: busy ? null : chooseReference),
            if (keyboardOnly)
              IconButton(
                  tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                  icon: const Icon(Icons.keyboard_hide_outlined),
                  onPressed: focus.unfocus)
            else if (showInvite && editing == null)
              TextButton(
                style: TextButton.styleFrom(
                    minimumSize: const Size(44, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 6)),
                onPressed: busy
                    ? null
                    : canAsk
                        ? insertMention
                        : _showInlineIssue,
                child: const Text('@AI',
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            Expanded(
              child: MessageInput(
                controller: input,
                onSend: save,
                style: const TextStyle(fontSize: 17, height: 1.45),
                focusNode: focus,
                maxLines: maxLines,
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: colors.surface,
                  hintText: hint,
                  hintMaxLines: 1,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                  enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: colors.outlineVariant)),
                  focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide:
                          BorderSide(color: colors.primary, width: 1.5)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextFieldTapRegion(
                child: ValueListenableBuilder(
              valueListenable: input,
              builder: (_, value, child) {
                final invite = canMention && mention.hasMatch(input.text);
                return Tooltip(
                  message: invite ? l.thoughtMentionHint : l.commonSave,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: EdgeInsets.zero,
                        shape: const CircleBorder()),
                    onPressed:
                        busy || input.text.trim().isEmpty ? null : () => save(),
                    child: Icon(
                        invite
                            ? Icons.auto_awesome_outlined
                            : editing != null
                                ? Icons.check
                                : Icons.arrow_upward_rounded,
                        size: 22),
                  ),
                );
              },
            )),
          ]),
        ]),
      ),
    );
  }

  Widget _discussion(
      L10n l, ColorScheme colors, ThoughtThread tree, List<ThoughtRow> rows) {
    if (notes == null) return const Center(child: CircularProgressIndicator());
    if (rows.isEmpty) {
      return Center(
          child: Text(l.thoughtHint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.onSurfaceVariant, fontSize: 16)));
    }
    final indices = {for (final (i, row) in rows.indexed) row.post: i};
    return NotificationListener<ScrollNotification>(
      onNotification: _onScroll,
      child: LayoutBuilder(builder: (_, viewport) {
        return ScrollablePositionedList.builder(
          physics: const AlwaysScrollableScrollPhysics(),
          itemScrollController: scroll,
          itemPositionsListener: positions,
          itemCount: rows.length,
          padding: EdgeInsets.only(bottom: _tailSpace),
          itemBuilder: (_, i) =>
              item(viewport.maxHeight, i, rows, indices, l, colors, tree),
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final list = notes;
    final tree = ThoughtThread(list ?? []);
    final rows = tree.visible(collapsed);
    final posts = _discussion(l, colors, tree, rows);
    final locked = list?.any((note) => note.isThought) ?? false;
    return LayoutBuilder(builder: (context, constraints) {
      final line = MediaQuery.textScalerOf(context).scale(17);
      final composing = editing != null || reply != null;
      final height = constraints.maxHeight;
      final fixed = 108 + (composing ? 48 : 0) + (error == null ? 0 : 3 * line);
      final keyboardOnly = height < fixed + 2 * line;
      final compact = height < fixed + 8 * line;
      final showOriginal =
          !compact || (widget.write && height >= 130 + 2 * line);
      final showScope = !compact &&
          !composing &&
          list != null &&
          !locked &&
          selection != null &&
          widget.write;
      return ColoredBox(
        color: colors.surface,
        child: Column(children: [
          if (!keyboardOnly)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 16, end: 4),
              child: Row(children: [
                Flexible(
                    child: Text('${l.thoughts} · ${list?.length ?? 0}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700, fontSize: 19))),
                const SizedBox(width: 12),
                Icon(Icons.lock_outline_rounded,
                    size: 15, color: colors.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                    child: Text(
                        locked ? l.thoughtSelectionLocked : l.thoughtPrivate,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: colors.onSurfaceVariant, fontSize: 13))),
                IconButton(
                    tooltip: widget.allowAI ? l.thoughtHelp : l.thoughtDraft,
                    icon: const Icon(Icons.info_outline, size: 20),
                    onPressed: () => showHelp(l)),
                if (ReaderDesktop.of(context) == null) const CloseButton(),
              ]),
            ),
          if (showOriginal)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: original(
                  quote.selectedText!, height > 450 || showScope ? 2 : 1),
            ),
          if (showScope)
            IgnorePointer(
              ignoring: busy,
              child: SelectionScopeBar(
                  value: selection!,
                  onBusy: (value) => setState(() => busy = value),
                  onChanged: changeRange),
            ),
          // The quote and selection controls have already taken their space.
          // Let a tall editor or attachment scroll inside what remains.
          Expanded(child: LayoutBuilder(builder: (_, room) {
            // Keep the last typed lines on screen when the keyboard
            // closes. A typical half sheet also fits a four-line draft.
            final editorHeight = room.maxHeight - (composing ? 48 : 0);
            final maxLines = editorHeight >= 56 + line * 6 ? 4 : 2;
            return Column(children: [
              Expanded(child: posts),
              if (room.maxHeight >= 1)
                Divider(height: 1, color: colors.outlineVariant),
              ConstrainedBox(
                constraints: BoxConstraints(
                    maxHeight: room.maxHeight >= 1 ? room.maxHeight - 1 : 0),
                child: SingleChildScrollView(
                  reverse: true,
                  child: composer(l, colors,
                      tree: tree,
                      rows: rows,
                      compact: compact,
                      keyboardOnly: keyboardOnly,
                      maxLines: maxLines),
                ),
              ),
            ]);
          })),
        ]),
      );
    });
  }
}
