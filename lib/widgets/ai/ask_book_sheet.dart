import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_discussion.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/widgets/ai/reading_questions.dart';
import 'package:anx_reader/widgets/ai/reading_guide.dart';
import 'package:anx_reader/widgets/ai/book_recall.dart';
import 'package:anx_reader/service/book_index/recall.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:anx_reader/service/book_index/embedding_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';

typedef ReadingComparison = ({BookNote note, AiReadingQuoteContext current});

Future<BookPassage?> showAskBookSheet(BuildContext context, Book book,
        {String? locator,
        String? recallTerm,
        AiReadingQuoteContext? selection,
        VoidCallback? onContinue,
        VoidCallback? onDiscussions,
        ReadingComparison? comparison}) =>
    showModalBottomSheet<BookPassage>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 720),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: FractionallySizedBox(
            heightFactor: .89,
            child: AskBookSheet(
                book: book,
                locator: locator,
                recallTerm: recallTerm,
                selection: selection,
                onContinue: onContinue,
                onDiscussions: onDiscussions,
                comparison: comparison)),
      ),
    );

class AskBookSheet extends ConsumerStatefulWidget {
  const AskBookSheet(
      {super.key,
      required this.book,
      this.locator,
      this.recallTerm,
      this.selection,
      this.onContinue,
      this.onDiscussions,
      this.comparison});
  final ReadingComparison? comparison;
  final String? locator;
  final String? recallTerm;
  final AiReadingQuoteContext? selection;
  final VoidCallback? onContinue;
  final VoidCallback? onDiscussions;
  final Book book;
  @override
  ConsumerState<AskBookSheet> createState() => _AskBookSheetState();
}

class _AskBookSheetState extends ConsumerState<AskBookSheet> {
  final _query = TextEditingController();
  final _retellFocus = FocusNode();
  final _guideResult = GlobalKey();
  final _scroll = ScrollController();
  final _index = BookIndex.instance;
  List<BookPassage> _sources = [];
  List<BookCitation> _citations = const [];
  Map<int, String> _quotes = const {};
  String _answer = '';
  String? _notice;
  String? _status;
  PassageScope? _previousScope;
  bool get _inGuide => _previousScope != null;
  bool _recall = false;
  bool _isSummary = false;
  bool _saved = false;
  PassageScope _scope = PassageScope.whole;
  AiProvider? _provider;
  String _model = 'text-embedding-3-small';
  EmbeddingClient? _client;
  CancelableLangchainRunner? _runner;
  StreamSubscription<String>? _stream;
  int _request = 0;
  final _job = LocalIndex.instance;
  LocalModel? _local;
  ({int total, int done, int bytes})? _stats;

  @override
  void initState() {
    super.initState();
    if (widget.comparison != null) return;
    if (widget.selection != null) _previousScope = _scope;
    if (widget.recallTerm != null) {
      _previousScope = _scope;
      _recall = true;
    }
    _job.addListener(_jobChanged);
    _refresh();
  }

  void _jobChanged() {
    if (!mounted) return;
    if (!_job.busy) _refresh();
    setState(() {});
  }

  Future<void> _refresh() async {
    try {
      final selected = await selectedLocalModel();
      if (!mounted) return;
      setState(() => _local = selected);
      final info =
          (await _index.inventory(bookId: widget.book.id))[widget.book.id];
      if (mounted && selected == _local) {
        setState(() => _stats = info == null
            ? null
            : (
                total: info.total,
                done: info.models[selected?.key] ?? 0,
                bytes: info.bytes
              ));
      }
    } catch (_) {
      // Unsupported or unavailable files are reported when the user searches.
    }
  }

  Future<void> _settings() async {
    await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const EmbeddingSettingsPage()));
    if (mounted) {
      setState(() => _provider = null);
      await _refresh();
    }
  }

  Future<void> _rebuild() async {
    final l = L10n.of(context);
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: Text(l.bookVectorRedo),
                content: Text(l.bookVectorCheck),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(l.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(l.commonOk)),
                ]));
    if (ok != true || !mounted || _job.busy) return;
    final id = _begin(l.bookSearching);
    try {
      await _index.rebuild(widget.book);
    } catch (e) {
      if (_active(id))
        setState(() {
          _status = null;
          _notice = e is NoBookText ? l.bookNoText : l.bookIndexError;
        });
      return;
    }
    await _refresh();
    if (!_active(id)) return;
    setState(() => _status = null);
    if (_local != null) await _job.start(widget.book, _local!);
  }

  bool _active(int id) => mounted && id == _request;
  void _stop() {
    _request++;
    _client?.cancel();
    _client = null;
    _runner?.cancel();
    _runner = null;
    _stream?.cancel();
    _stream = null;
    _status = null;
  }

  @override
  void dispose() {
    _job.removeListener(_jobChanged);
    _stop();
    _query.dispose();
    _retellFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _configure() async {
    if (_provider != null) {
      setState(() => _provider = null);
      return;
    }
    final all = ref.read(aiProvidersProvider);
    final pinned = getAiRoute(AiScenario.embedding);
    final preferred =
        pinned == null ? null : resolveAiProvider(all, AiScenario.embedding);
    const protocols = {AiProtocol.openai, AiProtocol.responses};
    final providers = [
      for (final p in all)
        if (p.enabled && p.hasValidKey)
          if (preferred != null &&
              preferred.id == p.id &&
              protocols.contains(preferred.protocol))
            preferred
          else if (protocols.contains(p.protocol))
            p,
    ];
    final l = L10n.of(context);
    if (providers.isEmpty ||
        (pinned != null && !providers.contains(preferred))) {
      setState(() => _notice = l.bookConfigure);
      return;
    }
    var selected = preferred ?? providers.first;
    var name = preferred?.model ?? _model;
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
            builder: (ctx, refresh) => AlertDialog(
                    title: Text(l.bookSemantic),
                    scrollable: true,
                    content: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(l.bookSemanticNotice),
                      const SizedBox(height: 12),
                      DropdownButton<AiProvider>(
                        isExpanded: true,
                        value: selected,
                        items: [
                          for (final p in providers)
                            DropdownMenuItem(
                                value: p,
                                child: Text(p.title,
                                    overflow: TextOverflow.ellipsis))
                        ],
                        onChanged: (p) {
                          if (p != null) refresh(() => selected = p);
                        },
                      ),
                      Text(Uri.tryParse(selected.url)?.host ?? ''),
                      TextFormField(
                          initialValue: name,
                          onChanged: (s) => refresh(() => name = s.trim()),
                          decoration: InputDecoration(labelText: l.bookModel)),
                    ]),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(l.commonCancel)),
                      FilledButton(
                          onPressed: name.isEmpty
                              ? null
                              : () => Navigator.pop(ctx, true),
                          child: Text(l.commonOk)),
                    ])));
    if (ok == true && mounted)
      setState(() {
        _provider = selected;
        _model = name;
        _notice = null;
      });
  }

  int _begin(String label, {bool summary = false}) {
    FocusManager.instance.primaryFocus?.unfocus();
    _stop();
    if (!_inGuide && _scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _isSummary = summary;
      _saved = false;
      _status = label;
      _answer = '';
      _notice = null;
      if (!summary) {
        _sources = [];
        _citations = const [];
        _quotes = const {};
      }
    });
    return _request;
  }

  void _resetGuide({bool toggle = false, bool recall = false}) {
    if (toggle || !_recall) FocusManager.instance.primaryFocus?.unfocus();
    _stop();
    if ((toggle || !_recall) && _scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      if (toggle) {
        _recall = recall;
        if (_inGuide) {
          _scope = _previousScope!;
          _previousScope = null;
        } else {
          _previousScope = _scope;
        }
      }
      _sources = [];
      _citations = const [];
      _quotes = const {};
      _notice = null;
      _answer = '';
      _isSummary = false;
      _saved = false;
    });
  }

  void _revealResult(int id) {
    if (_active(id) && (_notice != null || _answer.isNotEmpty)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final result = _guideResult.currentContext;
        if (_active(id) && result != null) {
          Scrollable.ensureVisible(result,
              alignment: .2, duration: const Duration(milliseconds: 200));
        }
      });
    }
  }

  Future<void> _askRecall(RecallQuery query, List<BookPassage> passages) async {
    if (passages.isEmpty) return;
    final l = L10n.of(context);
    final prompt = query.kind == RecallKind.person
        ? l.recallPersonPrompt
        : l.recallIdeaPrompt;
    final id = _begin(l.bookSearching);
    setState(() {
      _scope = PassageScope.read;
      _sources = passages;
    });
    await _question(id, '${query.names.join(' / ')}\n$prompt', recall: query);
    _revealResult(id);
  }

  Future<void> _askGuide(GuideRequest request) async {
    final l = L10n.of(context);
    final id = _begin(l.bookSearching);
    try {
      final sources =
          await guideSources(widget.book, widget.locator ?? '', request);
      if (!_active(id)) return;
      if (sources.isEmpty) {
        setState(() {
          _status = null;
          _notice = l.bookScopeEmpty;
        });
        return;
      }
      setState(() {
        _scope = request.scope;
        _sources = sources;
      });
      await _question(id, request.question,
          task: request.task,
          highlight: request.highlight,
          retelling: request.task == ReadingTask.retell ? request.input : null);
      _revealResult(id);
    } catch (_) {
      if (_active(id))
        setState(() {
          _status = null;
          _notice = l.bookIndexError;
        });
    }
  }

  Future<void> _compare(ReadingComparison pair) async {
    final l = L10n.of(context);
    final input = _query.text.trim();
    final id = _begin(l.bookSearching);
    final note = pair.note;
    final current = pair.current;
    try {
      final sources = note.bookId == widget.book.id &&
              current.bookId == widget.book.id &&
              note.cfi != current.cfi
          ? await _index.comparison(
              widget.book,
              (locator: note.cfi, text: note.content),
              (locator: current.cfi ?? '', text: current.selectedText ?? ''))
          : <BookPassage>[];
      if (!_active(id)) return;
      if (sources.length != 2) {
        setState(() {
          _status = null;
          _notice = l.bookCompareMissing;
        });
        return;
      }
      setState(() => _sources = sources);
      await _question(id, input.isEmpty ? l.bookComparePrompt : input);
    } catch (_) {
      if (_active(id))
        setState(() {
          _status = null;
          _notice = l.bookIndexError;
        });
    }
  }

  Future<void> _search(
      {required bool ask, bool semantic = false, bool keywords = false}) async {
    final query = _query.text.trim();
    if (query.isEmpty) return;
    final l = L10n.of(context);
    final id = _begin(l.bookSearching);
    try {
      if (semantic && _provider != null) {
        final current =
            loadAiProviders().where((p) => p.id == _provider!.id).firstOrNull;
        if (current == null ||
            !current.enabled ||
            !current.hasValidKey ||
            current.url != _provider!.url) {
          setState(() {
            _provider = null;
            _notice = l.bookConfigure;
            _status = null;
          });
          return;
        }
        _client = EmbeddingClient(
            current.copyWith(protocol: current.protocolFor(_model)), _model);
      }
      final local = keywords || semantic ? null : _local;
      if (local != null) {
        final ready = await _job.start(widget.book, local);
        if (!_active(id)) return;
        if (!ready) {
          setState(() {
            _status = null;
            _notice = _job.busy
                ? l.bookVectorBusy
                : _job.failed
                    ? l.bookVectorError
                    : null;
          });
          return;
        }
      }
      var passages = local != null
          ? await _job.search(widget.book, local, query,
              scope: _scope, locator: widget.locator)
          : await _index.search(widget.book, query,
              semantic: _client,
              scope: _scope,
              locator: widget.locator, onProgress: (count) {
              if (_active(id))
                setState(() => _status = '${l.bookVectors} · $count');
            });
      if (!_active(id)) return;
      _client?.cancel();
      _client = null;
      if (ask && _scope == PassageScope.whole) {
        passages = await includeReadingPosition(
            widget.book, widget.locator, query, passages);
        if (!_active(id)) return;
      }
      setState(() {
        _sources = passages;
        _status = null;
        if (passages.isEmpty)
          _notice =
              _scope == PassageScope.whole ? l.bookNoMatches : l.bookScopeEmpty;
      });
      if (ask && passages.isNotEmpty) {
        await _question(id, query);
      }
    } catch (e) {
      if (_active(id))
        setState(() {
          _stop();
          _notice = e is NoBookText
              ? l.bookNoText
              : semantic
                  ? l.bookEmbedError
                  : l.bookIndexError;
        });
    }
  }

  Future<void> _recap() async {
    final l = L10n.of(context);
    _scope = PassageScope.read;
    _provider = null;
    final id = _begin(l.bookSearching);
    try {
      final recent = await _index.recent(widget.book, widget.locator ?? '');
      if (!_active(id)) return;
      setState(() {
        _sources = recent.reversed.toList();
        if (recent.isEmpty) {
          _status = null;
          _notice = l.bookReadEmpty;
        }
      });
      if (recent.isNotEmpty) await _question(id, l.bookRecapPrompt);
    } catch (_) {
      if (_active(id))
        setState(() {
          _status = null;
          _notice = l.bookIndexError;
        });
    }
  }

  Future<void> _question(int id, String query,
      {ReadingTask? task,
      String? highlight,
      RecallQuery? recall,
      String? retelling}) async {
    final l = L10n.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final target = resolveAiProvider(loadAiProviders(), AiScenario.book);
    if (target == null || !target.hasValidKey || target.url.trim().isEmpty) {
      setState(() {
        _status = null;
        _notice = l.aiSessionChooseModel;
      });
      return;
    }
    final turn = BookDiscussion(
        task: task,
        retelling: retelling,
        recall: recall,
        highlight: highlight,
        question: query,
        sources: _sources,
        scope: _scope,
        target: target,
        selections: widget.comparison == null
            ? null
            : [
                widget.comparison!.note.content,
                widget.comparison!.current.selectedText!
              ]);
    setState(() => _status = l.bookThinking);
    try {
      if (!await confirmBookQuestion(context, turn, widget.book.isPdf) ||
          !_active(id)) return;
      _runner = CancelableLangchainRunner();
      final response = await turn.answer(locale, _runner!,
          feedbackLabel: (kind) => switch (kind) {
                FeedbackKind.match => l.guideMatch,
                FeedbackKind.revise => l.guideRevise,
                FeedbackKind.missing => l.guideMissing,
                FeedbackKind.question => l.guideQuestion,
              });
      if (!_active(id)) return;
      setState(() {
        _answer = response.text;
        _citations = response.citations;
        _quotes = response.quotes;
        _notice = switch (response.status) {
          EvidenceStatus.insufficient => l.bookInsufficientEvidence,
          EvidenceStatus.invalid => l.bookUnverifiedAnswer,
          EvidenceStatus.supported => null,
        };
      });
      if (response.status != EvidenceStatus.supported) return;
      try {
        await ref.read(aiChatProvider.future);
        if (!_active(id)) return;
        final saved = await ref
            .read(aiChatProvider.notifier)
            .saveBookAnswer(widget.book, turn, response, newTopic: true);
        if (_active(id)) setState(() => _saved = saved != null);
      } catch (_) {
        if (_active(id)) setState(() => _notice = l.bookEvidenceFailed);
      }
    } catch (_) {
      if (_active(id)) setState(() => _notice = l.bookAiError);
    } finally {
      if (_active(id)) setState(() => _status = null);
    }
  }

  Future<void> _summarize(BookPassage passage) async {
    final l = L10n.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final id = _begin(l.bookSearching, summary: true);
    try {
      final key = await _index.ensure(widget.book);
      final chapter = await _index.chapter(key, passage.locator);
      if (!_active(id)) return;
      final digest = key.split(':').last;
      final entry = summaryKey(chapter.first, locale);
      final cached = await BookMemory.instance.read(digest, entry);
      if (!_active(id)) return;
      if (cached != null) {
        setState(() {
          _answer = cached;
          _notice = l.bookFromMemory;
          _status = null;
        });
      } else if (chapter.fold<int>(0, (n, p) => n + p.text.length) > 24000) {
        setState(() {
          _status = null;
          _notice = l.bookTooLong;
        });
      } else {
        _generate(id, summaryPrompt(chapter, locale),
            onAnswer: (answer) =>
                BookMemory.instance.write(digest, entry, answer));
      }
    } catch (_) {
      if (_active(id))
        setState(() {
          _status = null;
          _notice = l.bookIndexError;
        });
    }
  }

  void _generate(int id, String prompt,
      {Future<void> Function(String)? onAnswer}) async {
    final l = L10n.of(context);
    if (Prefs().shouldShowHint(HintKey.aiDataSharingConsent)) {
      final consent = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l.aiDataSharingTitle),
          content: Text(l.aiDataSharingContent),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l.aiDataSharingAgree)),
          ],
        ),
      );
      if (!_active(id)) return;
      if (consent != true) {
        setState(() => _status = null);
        return;
      }
      Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    }
    setState(() => _status = l.bookThinking);
    _runner = CancelableLangchainRunner();
    var pending = '';
    _stream = aiGenerateStream([ChatMessage.humanText(prompt)],
            ref: ref, runner: _runner, scenario: AiScenario.summary)
        .listen(
            (value) {
              if (!_active(id)) return;
              pending = splitReasoningEnvelope(value).answerContent;
              if (_isSummary) setState(() => _answer = pending);
            },
            onError: (Object error) {
              if (_active(id))
                setState(() {
                  _status = null;
                  _notice = l.bookAiError;
                });
            },
            cancelOnError: true,
            onDone: () async {
              if (!_active(id)) return;
              if (pending.trim().isEmpty ||
                  pending.startsWith('Error:') ||
                  pending == 'AI service not configured') {
                setState(() {
                  _answer = '';
                  _notice = l.bookAiError;
                  _status = null;
                });
                return;
              }
              setState(() => _status = null);
              if (onAnswer != null) {
                try {
                  await onAnswer(_answer);
                } catch (_) {
                  if (_active(id))
                    setState(() => _notice = l.bookMemoryWriteError);
                }
              }
            });
  }

  void _open(int index, {int? claim}) {
    final citation = claim != null && claim < _citations.length
        ? _citations[claim]
        : _citations.where((c) => c.number == index + 1).firstOrNull;
    if (citation == null) {
      Navigator.pop(context, _sources[index]);
      return;
    }
    BookEvidenceView.preview(context, citation,
        book: () async => widget.book,
        onOpen: (p) => Navigator.pop(context, p));
  }

  Widget _indexControls(L10n l, bool busy) {
    final running = _job.active(widget.book, _local);
    final total = running ? _job.total : _stats?.total ?? 0;
    final done = running ? _job.done : _stats?.done ?? 0;
    final bytes = _stats?.bytes;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
            child: ListTile(
          title: Text(_local?.title ?? l.embeddingSettingsTitle,
              maxLines: 2, overflow: TextOverflow.ellipsis),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.tune),
          onTap: busy || _job.busy ? null : _settings,
          subtitle: Text([
            if (_local != null) '$done / $total',
            if (bytes != null)
              '${l.bookVectorSize} ${(bytes / 1024 / 1024).toStringAsFixed(2)} MB',
          ].join(' · ')),
        )),
        if (running)
          IconButton(
              tooltip: l.bookVectorPause,
              onPressed: _job.paused ? null : _job.pause,
              icon: const Icon(Icons.pause))
        else if (_local != null && (done < total || total == 0))
          IconButton(
              tooltip: done > 0 ? l.bookVectorContinue : l.bookVectorBuild,
              onPressed: busy || _job.busy
                  ? null
                  : () => _job.start(widget.book, _local!),
              icon: const Icon(Icons.play_arrow_outlined)),
        IconButton(
            tooltip: l.bookVectorRedo,
            onPressed: busy || _job.busy ? null : _rebuild,
            icon: const Icon(Icons.refresh)),
      ]),
      if (running)
        LinearProgressIndicator(value: total == 0 ? null : done / total),
      if (_job.matches(widget.book, _local) && _job.failed)
        Text(l.bookVectorError),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final busy = _status != null;
    final pair = widget.comparison;
    return SafeArea(
        top: false,
        child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            children: [
              Row(children: [
                if (_inGuide)
                  BackButton(onPressed: () => _resetGuide(toggle: true)),
                Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                      Text(
                          _inGuide
                              ? (_recall ? l.recallTitle : l.guideTitle)
                              : pair == null
                                  ? l.askThisBook
                                  : l.bookCompare,
                          style: theme.textTheme.titleLarge),
                      Text(widget.book.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall),
                    ])),
                IconButton(
                    onPressed: () => Navigator.pop(context),
                    tooltip:
                        MaterialLocalizations.of(context).closeButtonTooltip,
                    icon: const Icon(Icons.close)),
              ]),
              const SizedBox(height: 16),
              if (_inGuide) ...[
                if (_recall)
                  BookRecallPanel(
                      book: widget.book,
                      locator: widget.locator ?? '',
                      initialTerm: widget.recallTerm ?? _query.text,
                      busy: busy,
                      onAsk: _askRecall,
                      onReset: _resetGuide)
                else
                  ReadingGuidePanel(
                      book: widget.book,
                      selection: widget.selection,
                      retellFocus: _retellFocus,
                      onEdit: () {
                        if (_answer.isEmpty &&
                            _sources.isEmpty &&
                            _notice == null) return;
                        setState(() {
                          _answer = '';
                          _sources = [];
                          _quotes = const {};
                          _citations = const [];
                          _saved = false;
                          _notice = null;
                        });
                      },
                      locator: widget.locator ?? '',
                      busy: busy,
                      onAsk: _askGuide,
                      onReset: _resetGuide),
                if (busy)
                  TextButton.icon(
                      onPressed: () => setState(_stop),
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: Text(l.commonCancel)),
              ] else if (pair != null) ...[
                for (final (chapter, text) in [
                  (pair.note.chapter, pair.note.content),
                  (
                    pair.current.chapterTitle ?? '',
                    pair.current.selectedText ?? ''
                  ),
                ])
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(chapter,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: SelectableText(text),
                  ),
                TextField(
                    controller: _query,
                    minLines: 1,
                    maxLines: 3,
                    enabled: !busy,
                    decoration: InputDecoration(
                        hintText: l.bookCompareHint,
                        border: const OutlineInputBorder())),
                const SizedBox(height: 8),
                FilledButton.icon(
                    onPressed:
                        busy ? () => setState(_stop) : () => _compare(pair),
                    icon: Icon(busy
                        ? Icons.stop_circle_outlined
                        : Icons.compare_arrows),
                    label: Text(busy ? l.commonCancel : l.bookCompare)),
              ] else ...[
                Wrap(
                    spacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final scope in [
                        PassageScope.whole,
                        PassageScope.chapter,
                        PassageScope.read
                      ])
                        ChoiceChip(
                            label: Text(scopeName(l, scope, widget.book.isPdf)),
                            selected: _scope == scope,
                            onSelected: busy
                                ? null
                                : (_) {
                                    if (scope == _scope) return;
                                    setState(() {
                                      _scope = scope;
                                      if (scope != PassageScope.whole)
                                        _provider = null;
                                      _sources = [];
                                      _citations = const [];
                                      _quotes = const {};
                                      _answer = '';
                                      _notice = null;
                                      _saved = false;
                                    });
                                  }),
                      TextButton.icon(
                          icon: const Icon(Icons.explore_outlined),
                          onPressed:
                              busy ? null : () => _resetGuide(toggle: true),
                          label: Text(l.guideTitle)),
                      TextButton.icon(
                          icon: const Icon(Icons.manage_search_outlined),
                          onPressed: busy
                              ? null
                              : () => _resetGuide(toggle: true, recall: true),
                          label: Text(l.recallTitle)),
                      if (!widget.book.isPdf)
                        ReadingQuestionsButton(book: widget.book),
                      if (widget.onDiscussions != null)
                        TextButton(
                            onPressed: busy
                                ? null
                                : () {
                                    Navigator.pop(context);
                                    widget.onDiscussions!();
                                  },
                            child: Text(l.discussionsForBook)),
                      TextButton.icon(
                          icon: const Icon(Icons.history),
                          label: Text(l.bookRecap),
                          onPressed: busy ? null : _recap),
                    ]),
                if (_scope == PassageScope.read)
                  Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(l.bookReadHint,
                          style: theme.textTheme.bodySmall)),
                TextField(
                    controller: _query,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.search,
                    onSubmitted: busy ? null : (_) => _search(ask: false),
                    decoration: InputDecoration(
                        hintText: l.bookAskHint,
                        border: const OutlineInputBorder(),
                        isDense: true)),
                const SizedBox(height: 8),
                Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OutlinedButton.icon(
                          icon: const Icon(Icons.search),
                          label: Text(
                              _local == null ? l.bookLocal : l.embeddingHybrid),
                          onPressed: busy ? null : () => _search(ask: false)),
                      if (_local != null)
                        TextButton(
                            onPressed: busy
                                ? null
                                : () => _search(ask: false, keywords: true),
                            child: Text(l.embeddingKeywords)),
                      FilledButton.icon(
                          icon: const Icon(Icons.auto_awesome_outlined),
                          label: Text(l.bookAsk),
                          onPressed: busy
                              ? null
                              : () => _search(
                                  ask: true, semantic: _provider != null)),
                      if (busy)
                        IconButton(
                            onPressed: () => setState(_stop),
                            tooltip: l.commonCancel,
                            icon: const Icon(Icons.stop_circle_outlined)),
                    ]),
                _indexControls(l, busy),
                if (_scope == PassageScope.whole)
                  SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(l.bookRemoteSearch),
                      subtitle:
                          _provider == null ? null : Text(_provider!.title),
                      value: _provider != null,
                      onChanged: busy ? null : (_) => _configure()),
                if (_provider != null)
                  Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                          icon: const Icon(Icons.manage_search),
                          label: Text(l.bookSemantic),
                          onPressed: busy
                              ? null
                              : () => _search(ask: false, semantic: true))),
              ],
              if (busy) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: 8),
                Text(_status!, style: theme.textTheme.bodySmall),
              ],
              if (_inGuide) SizedBox(key: _guideResult, height: 8),
              if (_notice != null)
                Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(_notice!)),
              if (_saved)
                Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(l.bookEvidenceSaved, style: theme.textTheme.bodySmall),
                  if (widget.onContinue != null)
                    TextButton.icon(
                        onPressed: () {
                          Navigator.pop(context);
                          widget.onContinue!.call();
                        },
                        icon: const Icon(Icons.forum_outlined),
                        label: Text(l.aiHistoryContinue)),
                ]),
              if (_answer.isNotEmpty)
                Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: _isSummary
                        ? SelectableText(_answer)
                        : Text.rich(
                            TextSpan(children: [
                              for (final part
                                  in citationParts(_answer, _sources.length))
                                if (part.index == null)
                                  TextSpan(text: part.text)
                                else
                                  WidgetSpan(
                                      alignment: PlaceholderAlignment.middle,
                                      child: InkWell(
                                        onTap: () => _open(part.index!,
                                            claim: part.claim),
                                        child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 4, vertical: 2),
                                            child: Text(part.text,
                                                style: TextStyle(
                                                    color: theme
                                                        .colorScheme.primary,
                                                    fontWeight:
                                                        FontWeight.bold))),
                                      )),
                            ]),
                            style: theme.textTheme.bodyLarge)),
              if (_inGuide &&
                  _answer.isNotEmpty &&
                  _retellFocus.context != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    icon: const Icon(Icons.edit_outlined),
                    label: Text(l.guideRetry),
                    onPressed: () {
                      _retellFocus.requestFocus();
                      final field = _retellFocus.context;
                      if (field != null)
                        Scrollable.ensureVisible(field, alignment: .4);
                    },
                  ),
                ),
              if (pair != null && !busy)
                Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      icon: const Icon(Icons.edit_note_outlined),
                      label: Text(l.readingQuestionReflection),
                      onPressed: () => showReadingQuestions(
                          context, widget.book,
                          reflectOn: pair.note,
                          onOpenSource: () => Navigator.pop(context)),
                    )),
              if (_sources.isNotEmpty && (!_recall || _answer.isNotEmpty)) ...[
                const Divider(),
                Text(l.bookSources, style: theme.textTheme.titleSmall),
                for (final (i, p) in _sources.indexed)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('[${i + 1}] ${p.chapter}',
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(_quotes[i] ?? p.text,
                        maxLines: 3, overflow: TextOverflow.ellipsis),
                    onTap: () => _open(i),
                    trailing:
                        _inGuide || pair != null || _scope == PassageScope.read
                            ? null
                            : IconButton(
                                tooltip: widget.book.isPdf
                                    ? l.bookPageSummary
                                    : l.bookSummary,
                                onPressed: busy ? null : () => _summarize(p),
                                icon: const Icon(Icons.summarize_outlined)),
                  ),
              ]
            ]));
  }
}
