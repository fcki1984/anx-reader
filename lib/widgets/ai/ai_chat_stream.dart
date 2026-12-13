import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_discussion.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/widgets/ai/chat_compaction_dialog.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/page/thematic_reading_page.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/models/ai_quick_prompt_chip.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/ai/save_ai_note_dialog.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/apply_book_tags_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/create_book_note_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/mindmap_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/organize_bookshelf_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/study_cards_step_tile.dart';
import 'package:anx_reader/widgets/common/anx_button.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:skeletonizer/skeletonizer.dart';

export 'conversation_drawer.dart' show formatHistoryEntryAsMarkdown;

class AiChatStream extends ConsumerStatefulWidget {
  const AiChatStream({
    super.key,
    this.showThematicReading = false,
    this.readerBook,
    this.openDiscussions = false,
    this.currentLocator,
    this.onOpenPassage,
    this.bookId,
    this.bookTitle,
    this.initialMessage,
    this.initialImageBytes,
    this.initialQuoteContext,
    this.sendImmediate = false,
    this.quickPromptChips = const [],
    this.trailing,
    this.onCaptureCurrentPage,
  });

  final Book? readerBook;
  final bool showThematicReading;
  final bool openDiscussions;
  final String? Function()? currentLocator;
  final ValueChanged<BookPassage>? onOpenPassage;
  final int? bookId;
  final String? bookTitle;
  final String? initialMessage;
  final Uint8List? initialImageBytes;
  final AiReadingQuoteContext? initialQuoteContext;
  final bool sendImmediate;
  final List<AiQuickPromptChip> quickPromptChips;
  final List<Widget>? trailing;
  final Future<Uint8List?> Function()? onCaptureCurrentPage;

  @override
  ConsumerState<AiChatStream> createState() => AiChatStreamState();
}

class AiChatStreamState extends ConsumerState<AiChatStream> {
  final TextEditingController inputController = TextEditingController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  Stream<List<ChatMessage>>? _messageStream;
  StreamController<List<ChatMessage>>? _messageController;
  StreamSubscription<List<ChatMessage>>? _messageSubscription;
  final ScrollController _scrollController = ScrollController();

  bool _isStreaming = false;
  AiRoute? _sendingRoute;
  bool _isNearBottom = true;
  bool _showScrollToBottom = false;
  AiContextScope _contextScope = AiContextScope.free;

  late List<String> _suggestedPrompts;
  late List<String> _starterPrompts;
  double _fontSize = 14.0;
  Uint8List? _pendingImageBytes;
  AiReadingQuoteContext? _quoteContext;
  int? get _scopeBookId => widget.bookId ?? widget.initialQuoteContext?.bookId;
  String? get _scopeBookTitle =>
      widget.bookTitle ?? widget.initialQuoteContext?.bookTitle;
  bool _opening = false;
  PassageScope? _range;
  CancelableLangchainRunner? _bookRunner;
  String? _bookStatus;
  bool _keywords = false;
  AiChatHistoryEntry? get _activeHistory {
    final id = ref.read(aiChatProvider.notifier).currentSessionId;
    return id == null
        ? null
        : ref.read(aiHistoryProvider.notifier).findById(id);
  }

  void _restoreScope(AiChatHistoryEntry? entry) {
    final last = entry?.evidence[entry.messages.length - 1];
    _range = PassageScope.values
        .where((value) => value.name == last?.scope)
        .firstOrNull;
    _contextScope = AiContextScope.free;
  }

  bool _withSources = false;
  void showDiscussions() {
    if (!mounted) return;
    setState(() => _withSources = true);
    if (!_opening) _scaffoldKey.currentState?.openDrawer();
  }

  Future<void> resumeBookChat() async {
    if (_isStreaming) return;
    _messageStream = null;
    setState(() => _opening = true);
    await _openConversation();
  }

  void setPendingImage(Uint8List? bytes) {
    if (!mounted) return;
    setState(() {
      _pendingImageBytes = (bytes != null && bytes.isNotEmpty) ? bytes : null;
    });
  }

  void setQuoteContext(AiReadingQuoteContext? ctx) {
    if (!mounted) return;
    setState(() {
      _quoteContext = (ctx != null && !ctx.isEmpty) ? ctx : null;
      if (ctx?.hasImage == true) {
        _pendingImageBytes = ctx!.imageBytes;
      }
    });
    _resumeInlineConversation();
  }

  Future<void> _resumeInlineConversation() async {
    final quote = _quoteContext;
    if (quote == null ||
        _isStreaming ||
        (quote.inlineTurns.isEmpty && quote.inlineDraft.isEmpty)) {
      return;
    }
    await ref.read(aiChatProvider.future);
    if (!mounted || !identical(quote, _quoteContext) || _isStreaming) return;
    if (quote.inlineDraft.isNotEmpty) {
      inputController.text = quote.inlineDraft;
    }
    if (quote.inlineTurns.isEmpty) return;

    // Continue in a separate session without replaying requests or writing
    // over the chat that was open before the user expanded this selection.
    final messages = <ChatMessage>[];
    for (final turn in quote.inlineTurns) {
      messages.add(ChatMessage.humanText(messages.isEmpty
          ? quote.buildPromptEnvelope(turn.question)
          : turn.question));
      messages.add(ChatMessage.ai(turn.answer));
    }
    ref.read(aiChatProvider.notifier).restore(
          messages,
          sessionId: DateTime.now().microsecondsSinceEpoch.toString(),
        );
    setState(() {
      _quoteContext = null;
      _messageStream = null;
      _pendingImageBytes = null;
      _contextScope = AiContextScope.free;
    });
    _scrollToBottom(force: true);
  }

  List<Map<String, String>> _getQuickPrompts(BuildContext context) {
    return [
      {
        'label': L10n.of(context).aiQuickPromptExplain,
        'prompt': L10n.of(context).aiQuickPromptExplainText,
      },
      {
        'label': L10n.of(context).aiQuickPromptOpinion,
        'prompt': L10n.of(context).aiQuickPromptOpinionText,
      },
      {
        'label': L10n.of(context).aiQuickPromptSummary,
        'prompt': L10n.of(context).aiQuickPromptSummaryText,
      },
      {
        'label': L10n.of(context).aiQuickPromptAnalyze,
        'prompt': L10n.of(context).aiQuickPromptAnalyzeText,
      },
      {
        'label': L10n.of(context).aiQuickPromptSuggest,
        'prompt': L10n.of(context).aiQuickPromptSuggestText,
      },
    ];
  }

  @override
  void initState() {
    super.initState();
    _starterPrompts = [
      L10n.of(navigatorKey.currentContext!).quickPrompt1,
      L10n.of(navigatorKey.currentContext!).quickPrompt2,
      L10n.of(navigatorKey.currentContext!).quickPrompt3,
      L10n.of(navigatorKey.currentContext!).quickPrompt4,
      L10n.of(navigatorKey.currentContext!).quickPrompt5,
      L10n.of(navigatorKey.currentContext!).quickPrompt6,
      L10n.of(navigatorKey.currentContext!).quickPrompt7,
      L10n.of(navigatorKey.currentContext!).quickPrompt8,
      L10n.of(navigatorKey.currentContext!).quickPrompt9,
      L10n.of(navigatorKey.currentContext!).quickPrompt10,
      L10n.of(navigatorKey.currentContext!).quickPrompt11,
      L10n.of(navigatorKey.currentContext!).quickPrompt12,
    ];
    _fontSize = Prefs().aiChatFontSize;
    _quoteContext = (widget.initialQuoteContext != null &&
            !widget.initialQuoteContext!.isEmpty)
        ? widget.initialQuoteContext
        : null;
    _pendingImageBytes =
        widget.initialImageBytes ?? widget.initialQuoteContext?.imageBytes;
    inputController.text = widget.initialMessage ?? '';
    _withSources = widget.openDiscussions;
    _opening = _scopeBookId != null || _quoteContext != null;
    if (!_opening) _restoreScope(_activeHistory);
    if (_opening || widget.sendImmediate) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openConversation();
      });
    }
    _suggestedPrompts = _pickSuggestedPrompts();

    _scrollController.addListener(_onScrollChanged);

    _scrollToBottom(force: true);
  }

  Future<void> _openConversation() async {
    final id = _scopeBookId;
    await ref.read(aiChatProvider.future);
    if (!mounted) return;
    final chat = ref.read(aiChatProvider.notifier);
    final revision = chat.revision;
    try {
      if (_quoteContext?.inlineTurns.isNotEmpty == true) {
        await _resumeInlineConversation();
      } else if (id != null) {
        // Read the full library, independent of the current shelf filters.
        final books = await ref.read(conversationBooksProvider.future);
        if (!mounted) return;
        final entries = ref.read(aiHistoryProvider).valueOrNull ??
            await AiHistoryStore.readHistory();
        if (!mounted || revision != chat.revision || _scopeBookId != id) return;
        final candidates = entries
            .where((e) => !e.archived && books.resolve(e)?.id == id)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        final entry = candidates.firstOrNull;
        if (entry == null) {
          chat.clear();
          _restoreScope(null);
        } else {
          final hydrated = await AiHistoryStore.hydrateEntry(entry);
          if (!mounted || revision != chat.revision || _scopeBookId != id)
            return;
          chat.loadHistoryEntry(hydrated);
          _restoreScope(hydrated);
        }
        if (_quoteContext?.inlineDraft.isNotEmpty == true)
          await _resumeInlineConversation();
      }
    } catch (_) {
      if (mounted && revision == chat.revision) {
        chat.clear();
        AnxToast.show(L10n.of(context).failedToLoadHistoryTip);
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
    if (!mounted) return;
    if (_withSources) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _withSources) _scaffoldKey.currentState?.openDrawer();
      });
    }
    if (widget.sendImmediate) _sendMessage();
    _scrollToBottom(force: true);
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final distanceFromBottom = pos.maxScrollExtent - pos.pixels;
    final nearBottom = distanceFromBottom <= 96.0;
    if (nearBottom != _isNearBottom ||
        (!nearBottom && !_showScrollToBottom) ||
        (nearBottom && _showScrollToBottom)) {
      setState(() {
        _isNearBottom = nearBottom;
        _showScrollToBottom = !nearBottom && pos.maxScrollExtent > 180;
      });
    }
  }

  @override
  void dispose() {
    _bookRunner?.cancel();
    _scrollController.removeListener(_onScrollChanged);
    inputController.dispose();
    _messageSubscription?.cancel();
    _messageController?.close();
    _scrollController.dispose();
    super.dispose();
  }

  AiProvider? _providerById(List<AiProvider> providers, String id) {
    for (final p in providers) {
      if (p.id == id) return p;
    }
    return null;
  }

  List<String> _pickSuggestedPrompts() {
    final prompts = List<String>.from(_starterPrompts)..shuffle();
    return prompts.take(3).toList(growable: false);
  }

  void _scrollToBottom({bool force = false}) {
    if (!force && !_isNearBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  // ==================== History Drawer ====================

  Widget? _providerLogo(AiProvider? provider) {
    final logo = provider?.logoAsset;
    if (logo == null || logo.isEmpty) return null;
    return Image.asset(
      logo,
      width: 20,
      height: 20,
      errorBuilder: (_, __, ___) => const SizedBox(),
    );
  }

  Future<void> _handleHistoryTap(AiChatHistoryEntry entry) async {
    final scope = _scopeBookId;
    if (scope != null &&
        ref.read(conversationBooksProvider).valueOrNull?.resolve(entry)?.id !=
            scope) {
      return;
    }
    if (_isStreaming) {
      _cancelStreaming();
    }
    _messageSubscription?.cancel();
    _messageSubscription = null;
    final controller = _messageController;
    if (controller != null && !controller.isClosed) {
      await controller.close();
    }
    _messageController = null;

    final hydratedEntry = await AiHistoryStore.hydrateEntry(entry);
    if (!mounted ||
        scope != _scopeBookId ||
        _scaffoldKey.currentState?.isDrawerOpen != true ||
        ref.read(aiHistoryProvider.notifier).findById(entry.id) == null) {
      return;
    }
    ref.read(aiChatProvider.notifier).loadHistoryEntry(hydratedEntry);
    _restoreScope(hydratedEntry);

    setState(() {
      _messageStream = null;
    });

    _scaffoldKey.currentState?.closeDrawer();
    _scrollToBottom(force: true);
  }

  Future<void> _confirmDeleteHistory(AiChatHistoryEntry entry) async {
    final aiChatNotifier = ref.read(aiChatProvider.notifier);
    final currentSessionId = aiChatNotifier.currentSessionId;
    aiChatNotifier.markSessionDeleted(entry.id);
    if (currentSessionId == entry.id) {
      if (_isStreaming) {
        _cancelStreaming();
      }
      aiChatNotifier.clear();
      _restoreScope(null);
      setState(() {
        _messageStream = null;
      });
    }
    await ref.read(aiHistoryProvider.notifier).remove(entry.id);
  }

  Future<void> _confirmClearHistory() async {
    final aiChatNotifier = ref.read(aiChatProvider.notifier);
    aiChatNotifier.markAllSessionsDeleted();
    if (_isStreaming) {
      _cancelStreaming();
    }
    await ref.read(aiHistoryProvider.notifier).clear();
    if (!mounted) return;
    aiChatNotifier.clear();
    _restoreScope(null);
    setState(() {
      _messageStream = null;
    });
  }

  // ==================== Sending & Contextual Actions ====================

  String _applyScopePrefix(String message) {
    final reading = ref.read(currentReadingProvider);
    final bookTitle = reading.book?.title ?? _quoteContext?.bookTitle;
    final bookId = reading.book?.id ?? _quoteContext?.bookId;
    switch (_contextScope) {
      case AiContextScope.free:
        return message;
      case AiContextScope.currentChapter:
        final chapter = reading.chapterTitle?.trim() ?? '';
        final header = chapter.isNotEmpty
            ? '[Focus: Current Chapter "$chapter" — read `current_chapter_content` first if needed]'
            : '[Focus: Current Chapter — read `current_chapter_content` first if needed]';
        return '$header\n$message';
      case AiContextScope.bookNotes:
        final idHint = bookId != null ? ' (book_id=$bookId)' : '';
        final titleHint =
            bookTitle != null && bookTitle.isNotEmpty ? ' "$bookTitle"' : '';
        return '[Focus: Saved Notes for$titleHint$idHint — inspect `notes_search` first]\n$message';
    }
  }

  Future<void> _askWithSources(
      String question, PassageScope scope, List<ChatMessage>? prior,
      {required bool clearInput}) async {
    final book = widget.readerBook;
    final l = L10n.of(context);
    void notice(String text) => ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
    if (book == null) {
      notice(l.bookEvidenceInReader);
      return;
    }
    final chat = ref.read(aiChatProvider.notifier);
    final target = resolveAiProvider(
        ref.read(aiProvidersProvider), AiScenario.book,
        override: chat.sessionRoute);
    if (target == null || !target.hasValidKey || target.url.trim().isEmpty) {
      notice(l.aiSessionChooseModel);
      return;
    }
    final locale = Localizations.localeOf(context).toLanguageTag();
    final messages = prior ?? ref.read(aiChatProvider).requireValue;
    final evidence = _activeHistory?.evidence ?? const {};
    final previous = previousBookQuestion(messages, evidence, scope);
    final runner = CancelableLangchainRunner();
    final originalInput = inputController.text;
    final revision = chat.revision;
    bool active() =>
        mounted && _bookRunner == runner && revision == chat.revision;
    setState(() {
      _isStreaming = true;
      _messageStream = null;
      _bookStatus = l.bookSearching;
      _bookRunner = runner;
    });
    try {
      final matches = await BookDiscussion.search(
          book, scope, widget.currentLocator?.call(), question, previous,
          keywords: _keywords, priorEvidence: evidence[messages.length - 1]);
      if (!active()) return;
      if (matches.isEmpty) {
        notice(l.bookScopeEmpty);
        return;
      }
      final previousAnswer =
          verifiedPreviousReply(messages, evidence, scope, matches);
      final turn = BookDiscussion(
          question: question,
          sources: matches,
          scope: scope,
          target: target,
          previous: previousAnswer == null ? null : previous,
          previousAnswer: previousAnswer);
      if (!mounted ||
          !await confirmBookQuestion(context, turn, book.isPdf) ||
          !active()) return;
      setState(() => _bookStatus = l.bookEvidenceWaiting);
      final result = await turn.answer(locale, runner);
      if (!active()) return;
      if (result.status != EvidenceStatus.supported) {
        notice(result.status == EvidenceStatus.insufficient
            ? l.bookInsufficientEvidence
            : l.bookUnverifiedAnswer);
        return;
      }
      try {
        final saved = await chat.saveBookAnswer(book, turn, result,
            newTopic: false, prior: prior);
        if (!mounted || runner != _bookRunner) return;
        if (saved == null) {
          notice(l.bookEvidenceFailed);
          return;
        }
        if (clearInput && inputController.text == originalInput)
          inputController.clear();
        _quoteContext = null;
        _scrollToBottom(force: true);
      } catch (_) {
        if (mounted) notice(l.bookEvidenceFailed);
      }
    } catch (error) {
      if (active())
        notice(error is NoBookText
            ? l.bookNoText
            : error is LocalIndexUnavailable
                ? l.bookVectorError
                : _bookStatus == l.bookSearching
                    ? l.bookIndexError
                    : l.bookAiError);
    } finally {
      if (mounted && runner == _bookRunner)
        setState(() {
          _bookRunner = null;
          _bookStatus = null;
          _isStreaming = false;
        });
    }
  }

  void _sendMessage({
    List<ChatMessage>? regenerateHistory,
    bool organizeCurrentNotes = false,
    String? overrideMessage,
    bool applyQuoteEnvelope = true,
    AiScenario scenario = AiScenario.chat,
  }) {
    if (_isStreaming) {
      return;
    }

    if (_opening) return;
    final isRegenerate = regenerateHistory != null;
    final digest = isRegenerate
        ? ref.read(aiChatProvider.notifier).lastDigestBookId != null
        : organizeCurrentNotes;
    final rawInput = (overrideMessage ?? inputController.text).trim();
    final activeQuote = digest ? null : _quoteContext;
    final pendingImage =
        digest ? null : (_pendingImageBytes ?? activeQuote?.imageBytes);

    if (rawInput.isEmpty &&
        (pendingImage == null || pendingImage.isEmpty) &&
        (activeQuote == null || !activeQuote.hasText)) {
      return;
    }

    final chat = ref.read(aiChatProvider.notifier);
    final scope = _range;
    if (scope != null) {
      if (digest || pendingImage != null) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).bookEvidenceText)));
        return;
      }
      final question = applyQuoteEnvelope && activeQuote?.hasText == true
          ? activeQuote!.buildPromptEnvelope(rawInput.isEmpty
              ? L10n.of(context).aiActionExplainInContext
              : rawInput)
          : rawInput;
      unawaited(_askWithSources(question, scope, regenerateHistory,
          clearInput: overrideMessage == null));
      return;
    }
    final effectiveScenario = chat.scenarioFor(
      isRegenerate ? chat.lastScenario : scenario,
      hasImage: pendingImage?.isNotEmpty == true,
    );
    final provider = resolveAiProvider(
      ref.read(aiProvidersProvider),
      effectiveScenario,
      override: chat.sessionRoute,
    );
    if (provider == null ||
        !provider.hasValidKey ||
        provider.url.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).aiSessionChooseModel)),
      );
      return;
    }
    // Keep the displayed model, history and request in sync even if settings
    // change while the initial history entry is being saved.
    final route = AiRoute(providerId: provider.id, model: provider.model);
    if (isRegenerate) chat.restore(regenerateHistory);

    String message;
    if (applyQuoteEnvelope && activeQuote != null && !activeQuote.isEmpty) {
      final instruction = rawInput.isNotEmpty
          ? rawInput
          : (activeQuote.hasImage
              ? L10n.of(context).aiAttachedImage
              : L10n.of(context).aiActionExplainInContext);
      message = activeQuote.buildPromptEnvelope(instruction);
    } else {
      message =
          rawInput.isNotEmpty ? rawInput : L10n.of(context).aiAttachedImage;
    }

    if (!isRegenerate && !digest) {
      message = _applyScopePrefix(message);
    }

    if (overrideMessage == null) {
      inputController.clear();
    }

    _messageSubscription?.cancel();
    _messageController?.close();

    final effectiveBookId = activeQuote?.bookId ?? _scopeBookId;
    final effectiveBookTitle = activeQuote?.bookTitle ?? _scopeBookTitle;

    final controller = StreamController<List<ChatMessage>>();
    final stream = chat.sendMessageStream(
      message,
      ref,
      isRegenerate,
      scenario: effectiveScenario,
      organizeCurrentNotes: digest,
      allowCompaction: _contextScope == AiContextScope.free,
      route: route,
      imageBytes: pendingImage,
      bookId: effectiveBookId,
      bookTitle: effectiveBookTitle,
    );

    setState(() {
      _sendingRoute = route;
      _pendingImageBytes = null;
      // Preserve bookId/cfi/existingNoteId metadata on quoteContext only until
      // user clears or replaces it, but clear text/image preview once sent so
      // follow-up turns don't re-quote the same passage repeatedly.
      if (_quoteContext != null && !isRegenerate) {
        _quoteContext = null;
      }
      _messageController = controller;
      _messageStream = controller.stream;
      _isStreaming = true;
      _isNearBottom = true;
      _showScrollToBottom = false;
    });

    _messageSubscription = stream.listen(
      (event) {
        controller.add(event);
        _scrollToBottom();
      },
      onError: (error, stack) {
        if (!controller.isClosed) {
          controller.close();
        }
        if (mounted) {
          final l10n = L10n.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(error is StateError
                  ? l10n.aiSessionChooseModel
                  : l10n.commonFailed),
            ),
          );
          setState(() {
            _isStreaming = false;
            _messageStream = null;
          });
        }
      },
      onDone: () {
        if (!controller.isClosed) {
          controller.close();
        }
        if (mounted) {
          setState(() {
            _isStreaming = false;
          });
          _resumeInlineConversation();
        }
      },
      cancelOnError: false,
    );
  }

  void _triggerContextualQuoteAction(String instruction, AiScenario scenario) {
    if (_isStreaming) return;
    _sendMessage(
      overrideMessage: instruction,
      scenario: scenario,
      applyQuoteEnvelope: true,
    );
  }

  void _useQuickPrompt(
    String prompt, {
    bool organizeCurrentNotes = false,
    bool sendImmediately = false,
    AiScenario scenario = AiScenario.chat,
  }) {
    if (organizeCurrentNotes) {
      _sendMessage(
          overrideMessage: prompt,
          scenario: scenario,
          organizeCurrentNotes: true);
      return;
    }
    final existing = inputController.text.trim();
    inputController.text = existing.isEmpty ? prompt : '$prompt $existing';
    inputController.selection = TextSelection.collapsed(
      offset: inputController.text.length,
    );
    if (sendImmediately) {
      _sendMessage(scenario: scenario);
    }
  }

  Future<void> _pickImageAttachment() async {
    if (_isStreaming) return;
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.first;
      Uint8List? bytes = file.bytes;
      if ((bytes == null || bytes.isEmpty) && file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      }
      if (bytes != null && bytes.isNotEmpty && mounted) {
        setState(() {
          _pendingImageBytes = bytes;
        });
      }
    } catch (e) {
      AnxToast.show('${L10n.of(context).commonFailed}: $e');
    }
  }

  Future<void> _captureCurrentPdfPage() async {
    if (_isStreaming || widget.onCaptureCurrentPage == null) return;
    try {
      final bytes = await widget.onCaptureCurrentPage!();
      if (bytes != null && bytes.isNotEmpty && mounted) {
        setState(() {
          _pendingImageBytes = bytes;
        });
      }
    } catch (e) {
      AnxToast.show('${L10n.of(context).commonFailed}: $e');
    }
  }

  void _clearMessage() {
    if (_isStreaming) {
      return;
    }
    _messageSubscription?.cancel();
    _messageSubscription = null;
    _messageController?.close();
    _messageController = null;
    setState(() {
      ref.read(aiChatProvider.notifier).clear();
      _restoreScope(null);
      _messageStream = null;
      _suggestedPrompts = _pickSuggestedPrompts();
    });
  }

  void _editAndResendUserMessage(int index, List<ChatMessage> messages) {
    if (_isStreaming || index < 0 || index >= messages.length) return;
    final message = messages[index];
    if (message is! HumanChatMessage) return;

    final priorHistory = messages.take(index).toList(growable: false);
    final images = extractChatMessageImageBytes(message);
    ref.read(aiChatProvider.notifier).restore(priorHistory);
    setState(() {
      _messageStream = null;
      inputController.text = chatMessageDisplayContent(message);
      inputController.selection = TextSelection.collapsed(
        offset: inputController.text.length,
      );
      _pendingImageBytes = images.isNotEmpty ? images.first : null;
    });
  }

  void _regenerateLastMessage() {
    if (_isStreaming) {
      return;
    }
    final messages = ref.read(aiChatProvider).value;
    if (messages == null || messages.isEmpty) {
      return;
    }

    for (int i = messages.length - 1; i >= 0; i--) {
      final message = messages[i];
      if (message is HumanChatMessage) {
        final history = messages.take(i).toList(growable: false);
        final images = extractChatMessageImageBytes(message);
        setState(() {
          inputController.text = chatMessageDisplayContent(message);
          _pendingImageBytes = images.isNotEmpty ? images.first : null;
        });
        _sendMessage(regenerateHistory: history, applyQuoteEnvelope: false);
        break;
      }
    }
  }

  void _copyMessageContent(String content) {
    final parsed = parseReasoningContent(content);
    final clipboardText = _buildCopyableText(parsed, content);
    Clipboard.setData(ClipboardData(text: clipboardText));
    AnxToast.show(L10n.of(context).notesPageCopied);
  }

  Future<void> _saveAssistantReplyToNote(String content) async {
    final parsed = parseReasoningContent(content);
    final cleanNoteText = _buildCopyableText(parsed, content);
    await showSaveAiReplyToNoteSheet(
      context: context,
      ref: ref,
      aiReplyText: cleanNoteText,
      quoteContext: widget.initialQuoteContext ?? _quoteContext,
    );
  }

  void _cancelStreaming() {
    if (!_isStreaming) return;
    ref.read(aiChatProvider.notifier).cancelCompaction();
    if (_bookRunner != null) {
      _bookRunner!.cancel();
      _bookRunner = null;
      _bookStatus = null;
    } else {
      cancelActiveAiRequest();
    }
    _messageSubscription?.cancel();
    _messageSubscription = null;
    _messageController?.close();
    _messageController = null;
    setState(() {
      _isStreaming = false;
      _messageStream = null;
    });
  }

  void _showFontSizeMenu(BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox?;
    final offset = renderBox?.localToGlobal(Offset.zero) ?? Offset.zero;
    final size = renderBox?.size ?? Size.zero;

    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy + size.height,
        offset.dx + size.width,
        offset.dy + size.height + 1,
      ),
      items: [
        PopupMenuItem(
          enabled: false,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: StatefulBuilder(
            builder: (context, setMenuState) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    L10n.of(context).aiChatFontSize,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  Row(
                    children: [
                      Text(
                        '${_fontSize.round()}',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      Expanded(
                        child: Slider(
                          value: _fontSize,
                          min: 10.0,
                          max: 24.0,
                          divisions: 14,
                          onChanged: (value) {
                            setMenuState(() {});
                            setState(() {
                              _fontSize = value;
                            });
                            Prefs().aiChatFontSize = value;
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  ChatMessage? _getLastAssistantMessage() {
    final messages = ref.watch(aiChatProvider).asData?.value;
    if (messages == null || messages.isEmpty) {
      return null;
    }

    for (int i = messages.length - 1; i >= 0; i--) {
      if (messages[i] is AIChatMessage) {
        return messages[i];
      }
    }
    return null;
  }

  // ==================== Context Bar & Quote Card ====================

  Widget _buildReadingContextBar(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final readingState = ref.watch(currentReadingProvider);
    final activeBook = readingState.isReading ? readingState.book : null;
    final persona = Prefs().aiReadingPersona;
    final reader = widget.readerBook;
    final indexed = reader != null && BookIndex.supports(reader);
    final Enum selected = _range ?? _contextScope;
    final entry = _activeHistory;
    final chat = ref.read(aiChatProvider.notifier);
    final target = selected == AiContextScope.free &&
            entry != null &&
            entry.completed &&
            entry.messageParents.isEmpty &&
            !_isStreaming
        ? resolveAiProvider(ref.watch(aiProvidersProvider), AiScenario.chat,
            override: chat.sessionRoute)
        : null;
    final compact = target != null && entry != null && target.hasValidKey
        ? ConversationCompaction(entry.id, target, entry.messages)
        : null;
    final options = <Enum, String>{
      AiContextScope.free: l10n.aiScopeFree,
      for (final scope in [
        PassageScope.read,
        PassageScope.chapter,
        PassageScope.whole
      ])
        if (indexed || _range == scope)
          scope: scopeName(l10n, scope, reader?.isPdf ?? false),
      if (activeBook != null && !indexed)
        AiContextScope.currentChapter: l10n.aiScopeChapter,
      if (activeBook != null) AiContextScope.bookNotes: l10n.aiScopeNotes,
    };

    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          if (options.length > 1) ...[
            const SizedBox(width: 6),
            PopupMenuButton<Enum>(
              key: const ValueKey('ai-scope'),
              tooltip: l10n.bookEvidenceRange,
              enabled: !_isStreaming,
              initialValue: selected,
              onSelected: (value) => setState(() {
                _range = value is PassageScope ? value : null;
                _contextScope =
                    value is AiContextScope ? value : AiContextScope.free;
              }),
              itemBuilder: (_) => [
                for (final option in options.entries)
                  CheckedPopupMenuItem<Enum>(
                      value: option.key,
                      checked: selected == option.key,
                      child: Text(option.value))
              ],
              child: Chip(
                  avatar: const Icon(Icons.manage_search, size: 16),
                  label: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(options[selected] ?? l10n.aiScopeFree,
                        style: theme.textTheme.labelSmall),
                    const Icon(Icons.expand_more, size: 16)
                  ]),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
            ),
            if (_range != null && widget.readerBook != null)
              Padding(
                  padding: const EdgeInsetsDirectional.only(start: 6),
                  child: FilterChip(
                      selected: _keywords,
                      label: Text(l10n.embeddingKeywords,
                          style: theme.textTheme.labelSmall),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onSelected: _isStreaming
                          ? null
                          : (v) => setState(() => _keywords = v))),
          ],
          if (compact != null && compact.supported) ...[
            const SizedBox(width: 6),
            ActionChip(
              avatar: const Icon(Icons.compress, size: 16),
              label: Text(
                  compact.saved == null ? l10n.chatCompact : l10n.chatCompacted,
                  style: theme.textTheme.labelSmall),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onPressed: () async {
                final revision = chat.revision;
                await showDialog<void>(
                  context: context,
                  builder: (_) => ChatCompactionDialog(
                      chat: compact,
                      current: () =>
                          mounted &&
                          revision == chat.revision &&
                          identical(_activeHistory, entry)),
                );
                if (mounted) setState(() {});
              },
            ),
          ],
          const SizedBox(width: 6),
          PopupMenuButton<AiReadingPersona>(
            enabled: !_isStreaming,
            tooltip: l10n.aiPersonaLabel,
            onSelected: (selected) {
              Prefs().aiReadingPersona = selected;
              setState(() {});
            },
            itemBuilder: (ctx) => AiReadingPersona.values
                .map(
                  (p) => PopupMenuItem<AiReadingPersona>(
                    value: p,
                    child: Row(
                      children: [
                        Icon(p.icon, size: 18),
                        const SizedBox(width: 8),
                        Expanded(child: Text(p.label(l10n))),
                        if (p == persona) const Icon(Icons.check, size: 16),
                      ],
                    ),
                  ),
                )
                .toList(growable: false),
            child: Chip(
              avatar: Icon(persona.icon, size: 15),
              label: Text(
                persona.label(l10n),
                style: theme.textTheme.labelSmall,
              ),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQuoteContextCard(BuildContext context) {
    final quote = _quoteContext;
    if (quote == null || quote.isEmpty) return const SizedBox.shrink();
    final l10n = L10n.of(context);
    final theme = Theme.of(context);

    final actions = <(IconData, String, String, AiScenario)>[
      (
        Icons.lightbulb_outline,
        l10n.aiActionExplainInContext,
        'Explain this passage clearly in the context of the current chapter and book, unpacking any domain concepts or references.',
        AiScenario.chat,
      ),
      (
        Icons.account_tree_outlined,
        l10n.aiActionBreakdownLogic,
        'Break down the core argument, supporting reasoning, and hidden assumptions of this passage in concise bullet points.',
        AiScenario.chat,
      ),
      (
        Icons.translate_outlined,
        l10n.aiActionDeepTranslate,
        'Translate this passage fluently and explain key vocabulary, idioms, or nuances in context.',
        AiScenario.chat,
      ),
      (
        Icons.hub_outlined,
        l10n.aiActionCrossReference,
        'Search this book and my saved notes (`book_content_search` and `notes_search`) to connect this passage with related concepts, characters, or earlier mentions.',
        AiScenario.chat,
      ),
      (
        Icons.bookmark_add_outlined,
        l10n.aiActionDistillNote,
        'Distill this passage into a crisp, memorable study note and call `create_book_note` so I can confirm saving it.',
        AiScenario.chat,
      ),
      (
        Icons.style_outlined,
        l10n.aiActionGenerateCards,
        'Create 3-4 active-recall study flashcards from this passage using the `study_cards` tool.',
        AiScenario.cards,
      ),
    ];

    return Container(
      margin: const EdgeInsets.fromLTRB(4, 4, 4, 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: theme.colorScheme.primary.withValues(alpha: 0.3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.format_quote_rounded,
                size: 16,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  quote.locationLabel.isNotEmpty
                      ? '${l10n.aiQuoteContextTitle} · ${quote.locationLabel}'
                      : l10n.aiQuoteContextTitle,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 15),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                onPressed: () {
                  setState(() {
                    _quoteContext = null;
                    _pendingImageBytes = null;
                  });
                },
              ),
            ],
          ),
          if (quote.hasText)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 6),
              child: Text(
                quote.selectedText!.trim(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 6,
              children: [
                for (final action in actions)
                  ActionChip(
                    avatar: Icon(action.$1, size: 15),
                    label: Text(
                      action.$2,
                      style: theme.textTheme.labelSmall,
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onPressed: _isStreaming
                        ? null
                        : () =>
                            _triggerContextualQuoteAction(action.$3, action.$4),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ==================== Build ====================

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final quickPrompts = _getQuickPrompts(context);
    final allProviders = ref.watch(aiProvidersProvider);
    final chatState = ref.watch(aiChatProvider);
    final chat = ref.read(aiChatProvider.notifier);
    final sessionRoute = chat.sessionRoute;
    final sending = _isStreaming ? _sendingRoute : null;
    final scenario = _range != null
        ? AiScenario.book
        : chat.scenarioFor(
            AiScenario.chat,
            hasImage:
                (_pendingImageBytes ?? _quoteContext?.imageBytes)?.isNotEmpty ==
                    true,
          );
    final provider = sending == null
        ? resolveAiProvider(allProviders, scenario, override: sessionRoute)
        : _providerById(allProviders, sending.providerId);
    final label = provider == null && sending == null
        ? l10n.aiSessionModelUnavailable
        : '${provider?.title ?? sending!.providerId} · ${sending?.model ?? provider!.model}';

    final aiService = PopupMenuButton<({AiRoute? route})>(
      enabled: !_isStreaming,
      tooltip: l10n.aiSessionModel,
      onSelected: (selection) => chat.selectSessionRoute(selection.route),
      itemBuilder: (context) => [
        PopupMenuItem(
          value: (route: null),
          child: Row(
            children: [
              Expanded(child: Text(l10n.aiSessionFollowScenario)),
              if (sessionRoute == null) const Icon(Icons.check, size: 16),
            ],
          ),
        ),
        const PopupMenuDivider(),
        for (final service in allProviders)
          if (service.enabled)
            for (final model in service.availableModels)
              PopupMenuItem(
                value: (route: AiRoute(providerId: service.id, model: model)),
                child: Row(
                  children: [
                    if (_providerLogo(service) case final logo?) ...[
                      logo,
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        '${service.title} · $model',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (sessionRoute?.providerId == service.id &&
                        sessionRoute?.model == model)
                      const Icon(Icons.check, size: 16),
                  ],
                ),
              ),
      ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_providerLogo(provider) case final logo?) ...[
            logo,
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              label,
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 4),
          const Icon(Icons.expand_more, size: 16),
        ],
      ),
    );

    Widget inputBox = FilledContainer(
      padding: const EdgeInsets.all(4),
      radius: 15,
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            _buildQuoteContextCard(context),
            if (_quoteContext == null || _quoteContext!.isEmpty)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const SizedBox.shrink(),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: Row(
                        spacing: 8,
                        children: quickPrompts.map((prompt) {
                          return ActionChip(
                            label: Text(prompt['label']!),
                            onPressed: () => _useQuickPrompt(prompt['prompt']!),
                          );
                        }).toList(),
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 4),
            if (_pendingImageBytes != null) ...[
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Image.memory(
                        _pendingImageBytes!,
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.aiAttachedImage,
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          setState(() => _pendingImageBytes = null),
                    ),
                  ],
                ),
              ),
            ],
            TextField(
              controller: inputController,
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.aiHintInputPlaceholder,
                border: InputBorder.none,
              ),
              maxLines: 5,
              minLines: 1,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _sendMessage(),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(child: aiService),
                IconButton(
                  tooltip: l10n.aiAttachImage,
                  icon:
                      const Icon(Icons.add_photo_alternate_outlined, size: 18),
                  visualDensity: VisualDensity.compact,
                  onPressed: _isStreaming ? null : _pickImageAttachment,
                ),
                if (widget.onCaptureCurrentPage != null)
                  IconButton(
                    tooltip: l10n.aiCaptureCurrentPage,
                    icon: const Icon(Icons.screenshot_outlined, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: _isStreaming ? null : _captureCurrentPdfPage,
                  ),
                IconButton(
                  icon: Icon(_isStreaming ? Icons.stop : Icons.send, size: 18),
                  onPressed: _isStreaming ? _cancelStreaming : _sendMessage,
                ),
              ],
            ),
          ],
        ),
      ),
    );

    Widget buildEmptyState() {
      final theme = Theme.of(context);

      Widget buildQuickChipColumn() {
        if (widget.quickPromptChips.isEmpty) {
          return const SizedBox.shrink();
        }

        final chips = <Widget>[];
        for (var i = 0; i < widget.quickPromptChips.length; i++) {
          final chip = widget.quickPromptChips[i];
          if (chip.organizeCurrentNotes &&
              !ref.watch(currentReadingProvider).isReading) continue;
          chips.add(
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 8.0),
              child: GestureDetector(
                onLongPress: () => _useQuickPrompt(chip.prompt,
                    organizeCurrentNotes: chip.organizeCurrentNotes,
                    sendImmediately: true,
                    scenario: chip.scenario),
                child: ActionChip(
                  avatar: Icon(chip.icon, size: 18),
                  label: Text(chip.label),
                  onPressed: () => _useQuickPrompt(chip.prompt,
                      organizeCurrentNotes: chip.organizeCurrentNotes,
                      sendImmediately: true,
                      scenario: chip.scenario),
                ),
              ),
            ),
          );
        }

        return Positioned(
          right: 16,
          bottom: 16,
          child: SizedBox(
            height: MediaQuery.of(context).size.height * 0.34,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: chips,
              ),
            ),
          ),
        );
      }

      return Stack(
        children: [
          if (widget.quickPromptChips.isEmpty)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.tryAQuickPrompt,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: _suggestedPrompts
                          .map(
                            (prompt) => GestureDetector(
                              onLongPress: () => _useQuickPrompt(
                                prompt,
                                sendImmediately: true,
                              ),
                              child: ActionChip(
                                label: Text(prompt),
                                onPressed: () => _useQuickPrompt(prompt),
                              ),
                            ),
                          )
                          .toList(growable: false),
                    ),
                  ],
                ),
              ),
            ),
          buildQuickChipColumn(),
        ],
      );
    }

    if (_opening) return const Center(child: CircularProgressIndicator());
    final sessionId = chat.currentSessionId;
    final active = sessionId == null
        ? null
        : ref.watch(
            aiHistoryProvider.select((history) => history.valueOrNull
                ?.where((entry) => entry.id == sessionId)
                .firstOrNull),
          );
    final topic = active == null ? '' : ConversationTitle.display(active);
    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        titleSpacing: 4,
        title: TextButton.icon(
          icon: const Icon(Icons.forum_outlined, size: 20),
          label: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _scopeBookId == null
                    ? l10n.aiHistoryChats
                    : l10n.aiHistoryContinue,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
              if (topic.isNotEmpty)
                Text(
                  topic,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
            ],
          ),
          onPressed: () => _scaffoldKey.currentState?.openDrawer(),
        ),
        actions: [
          if (widget.showThematicReading)
            TextButton.icon(
              icon: const Icon(Icons.library_books_outlined, size: 19),
              label: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 92),
                child: Text(l10n.topicRead, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              onPressed: _isStreaming
                  ? null
                  : () => Navigator.of(context, rootNavigator: true).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const ThematicReadingPage(),
                        ),
                      ),
            ),
          IconButton(
            icon: const Icon(Icons.edit_document),
            tooltip: l10n.aiHistoryNewTopic,
            onPressed: _isStreaming ? null : _clearMessage,
          ),
          Builder(
            builder: (context) => IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () => _showFontSizeMenu(context),
            ),
          ),
          if (widget.trailing != null) ...widget.trailing!,
        ],
      ),
      onDrawerChanged: (open) {
        if (!open && _withSources) setState(() => _withSources = false);
      },
      drawer: Drawer(
        child: ConversationDrawer(
          initialWithSources: _withSources,
          bookId: _scopeBookId,
          bookTitle: _scopeBookTitle,
          onOpen: _handleHistoryTap,
          onNewTopic: _isStreaming
              ? null
              : () {
                  _clearMessage();
                  _scaffoldKey.currentState?.closeDrawer();
                },
          onDelete: _confirmDeleteHistory,
          onClear: _confirmClearHistory,
        ),
      ),
      body: EnvVar.isAppStore &&
              Prefs().shouldShowHint(HintKey.aiDataSharingConsent)
          ? _buildDataSharingConsent(context)
          : Column(
              children: [
                _buildReadingContextBar(context),
                if (_bookStatus != null) ...[
                  const LinearProgressIndicator(),
                  Text(_bookStatus!,
                      style: Theme.of(context).textTheme.bodySmall),
                ],
                Expanded(
                  child: Stack(
                    children: [
                      _messageStream != null
                          ? StreamBuilder<List<ChatMessage>>(
                              stream: _messageStream,
                              builder: (context, snapshot) {
                                if (!snapshot.hasData) {
                                  return Skeletonizer.zone(
                                      child: Bone.multiText());
                                }

                                final messages = snapshot.data!;
                                if (messages.isEmpty) {
                                  return buildEmptyState();
                                }

                                return _buildMessageList(messages);
                              },
                            )
                          : chatState.when(
                              data: (messages) {
                                if (messages.isEmpty) {
                                  return buildEmptyState();
                                }

                                return _buildMessageList(messages);
                              },
                              loading: () =>
                                  Skeletonizer.zone(child: Bone.multiText()),
                              error: (error, stack) =>
                                  Center(child: Text('error: $error')),
                            ),
                      if (_showScrollToBottom)
                        Positioned(
                          right: 12,
                          bottom: 12,
                          child: FloatingActionButton.small(
                            heroTag: null,
                            onPressed: () {
                              setState(() {
                                _isNearBottom = true;
                                _showScrollToBottom = false;
                              });
                              _scrollToBottom(force: true);
                            },
                            child: const Icon(Icons.arrow_downward, size: 18),
                          ),
                        ),
                    ],
                  ),
                ),
                inputBox,
              ],
            ),
    );
  }

  Widget _buildDataSharingConsent(BuildContext context) {
    final theme = Theme.of(context);
    final maxWidth = MediaQuery.of(context).size.width * 0.9;
    final constrainedWidth = maxWidth > 500 ? 500.0 : maxWidth;

    return Container(
      color: theme.colorScheme.surface,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constrainedWidth),
            child: FilledContainer(
              padding: const EdgeInsets.all(24),
              radius: 20,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.privacy_tip_outlined,
                    size: 56,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    L10n.of(context).aiDataSharingTitle,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    L10n.of(context).aiDataSharingContent,
                    style: theme.textTheme.bodyMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  AnxButton(
                    onPressed: () {
                      Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
                      setState(() {});
                    },
                    child: Text(L10n.of(context).aiDataSharingAgree),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageList(List<ChatMessage> messages) {
    return ListView.builder(
      controller: _scrollController,
      itemCount: messages.length,
      itemBuilder: (context, index) {
        final message = messages[index];
        final isStreaming =
            _messageStream != null && index == messages.length - 1;
        return _buildMessageItem(message, index, messages, isStreaming);
      },
    );
  }

  Widget _buildMessageItem(
    ChatMessage message,
    int index,
    List<ChatMessage> allMessages,
    bool isStreaming,
  ) {
    final l10n = L10n.of(context);
    final isUser = message is HumanChatMessage;
    final saved = _activeHistory;
    final evidence = isUser ? null : saved?.evidence[index];
    final content = chatMessageDisplayContent(message);
    final userImages =
        isUser ? extractChatMessageImageBytes(message) : const <Uint8List>[];
    final parsed = parseReasoningContent(content);
    final isLongMessage = content.length > 300;
    final lastAssistantMessage = _getLastAssistantMessage();
    final isLastAssistant = !isUser &&
        (identical(message, lastAssistantMessage) ||
            index == allMessages.length - 1);

    return Padding(
      padding: EdgeInsets.only(
        bottom: 8.0,
        left: isUser ? 8.0 : 0,
        right: isUser ? 0 : 8.0,
      ),
      child: Row(
        mainAxisAlignment:
            isUser ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(width: 8),
          Flexible(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isUser
                    ? Theme.of(context).colorScheme.surfaceContainer
                    : Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.only(
                  topLeft: isUser ? const Radius.circular(12) : Radius.zero,
                  topRight: isUser ? Radius.zero : const Radius.circular(12),
                  bottomLeft: isUser ? Radius.zero : const Radius.circular(12),
                  bottomRight: isUser ? const Radius.circular(12) : Radius.zero,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isUser && userImages.isNotEmpty) ...[
                    for (final imgBytes in userImages)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              maxHeight: 180,
                              maxWidth: 260,
                            ),
                            child: Image.memory(
                              imgBytes,
                              fit: BoxFit.contain,
                            ),
                          ),
                        ),
                      ),
                  ],
                  isUser
                      ? (content.isNotEmpty
                          ? _buildCollapsibleText(content, isLongMessage)
                          : const SizedBox.shrink())
                      : _buildAssistantTimeline(parsed, isStreaming),
                  if (evidence != null &&
                      saved != null &&
                      index < saved.messages.length &&
                      chatMessageDisplayContent(saved.messages[index]) ==
                          content) ...[
                    BookEvidenceView(
                        evidence: evidence,
                        book: () async {
                          final book = widget.readerBook;
                          final catalog = book == null
                              ? await ref.read(conversationBooksProvider.future)
                              : ConversationBooks([book]);
                          return catalog.resolve(saved);
                        },
                        onOpen: widget.onOpenPassage),
                    if (index == 1 && !_isStreaming)
                      if (TopicRecord.fromChat(saved) case final record?)
                        TextButton.icon(
                          icon: const Icon(Icons.library_books_outlined),
                          label: Text(L10n.of(context).topicContinue),
                          onPressed: () => Navigator.of(context, rootNavigator: true).push(
                            MaterialPageRoute<void>(
                              builder: (_) => ThematicReadingPage(record: record, fromChat: true))),
                        ),
                  ],
                  if (isUser && !_isStreaming)
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 28),
                        ),
                        onPressed: () =>
                            _editAndResendUserMessage(index, allMessages),
                        icon: const Icon(Icons.edit_outlined, size: 14),
                        label: Text(
                          l10n.aiEditAndResend,
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                    ),
                  if (!isUser && !isStreaming) ...[
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      children: [
                        TextButton.icon(
                          onPressed: () => _saveAssistantReplyToNote(content),
                          icon:
                              const Icon(Icons.bookmark_add_outlined, size: 15),
                          label: Text(l10n.aiSaveToNote),
                        ),
                        if (isLastAssistant)
                          TextButton(
                            onPressed: _regenerateLastMessage,
                            child: Text(l10n.aiRegenerate),
                          ),
                        TextButton(
                          onPressed: () => _copyMessageContent(content),
                          child: Text(l10n.commonCopy),
                        ),
                      ],
                    ),
                    if (isLastAssistant &&
                        Prefs().aiShowFollowUpSuggestions &&
                        parsed.followUpSuggestions.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        l10n.aiFollowUpTitle,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final question in parsed.followUpSuggestions)
                            ActionChip(
                              avatar: const Icon(
                                Icons.subdirectory_arrow_right,
                                size: 14,
                              ),
                              label: Text(
                                question,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              visualDensity: VisualDensity.compact,
                              onPressed: () => _sendMessage(
                                overrideMessage: question,
                                applyQuoteEnvelope: false,
                              ),
                            ),
                        ],
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  String _buildCopyableText(ParsedReasoning parsed, String fallback) {
    final buffer = StringBuffer();
    var hasWrittenSection = false;

    void startSection() {
      if (hasWrittenSection) {
        buffer.writeln();
      } else {
        hasWrittenSection = true;
      }
    }

    for (final entry in parsed.answerTimeline) {
      if (entry.type == ParsedReasoningEntryType.reply) {
        final text = entry.text?.trim();
        if (text != null && text.isNotEmpty) {
          startSection();
          buffer.writeln(text);
        }
      }
    }

    final copyText = buffer.toString().trimRight();
    if (copyText.isEmpty) {
      return extractFollowUpSuggestions(fallback).cleanedContent;
    }
    return copyText;
  }

  Widget _buildAssistantTimeline(ParsedReasoning parsed, bool isStreaming) {
    if (parsed.timeline.isEmpty) {
      return isStreaming
          ? Skeletonizer.zone(child: Bone.multiText())
          : const SizedBox.shrink();
    }

    final reasoningWidgets = _buildTimelineWidgets(
      parsed.reasoningTimeline,
      fontSize: (_fontSize - 1).clamp(11.0, _fontSize).toDouble(),
    );
    final answerWidgets = _buildTimelineWidgets(
      parsed.answerTimeline,
      fontSize: _fontSize,
    );
    final widgets = <Widget>[];

    if (reasoningWidgets.isNotEmpty) {
      widgets.add(_buildThinkingPanel(reasoningWidgets));
    }
    if (answerWidgets.isNotEmpty) {
      if (widgets.isNotEmpty) {
        widgets.add(const SizedBox(height: 8));
      }
      widgets.addAll(answerWidgets);
    } else if (widgets.isEmpty && isStreaming) {
      widgets.add(Skeletonizer.zone(child: Bone.multiText()));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: widgets,
    );
  }

  List<Widget> _buildTimelineWidgets(
    List<ParsedReasoningEntry> timeline, {
    required double fontSize,
  }) {
    final widgets = <Widget>[];
    for (var i = 0; i < timeline.length; i++) {
      final entry = timeline[i];
      switch (entry.type) {
        case ParsedReasoningEntryType.reply:
          if (entry.text != null && entry.text!.trim().isNotEmpty) {
            widgets.add(
              StyledMarkdown(
                data: entry.text!,
                selectable: true,
                fontSize: fontSize,
              ),
            );
          }
          break;
        case ParsedReasoningEntryType.tool:
          if (entry.toolStep != null) {
            widgets.add(_buildToolTile(entry.toolStep!));
          }
          break;
      }

      if (i != timeline.length - 1) {
        widgets.add(const SizedBox(height: 8));
      }
    }
    return widgets;
  }

  Widget _buildThinkingPanel(List<Widget> children) {
    final theme = Theme.of(context);
    final accentColor = theme.colorScheme.secondary.withValues(alpha: 0.82);
    final subtleColor = theme.colorScheme.secondary.withValues(alpha: 0.68);
    return Theme(
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        initiallyExpanded: false,
        dense: true,
        visualDensity: VisualDensity.compact,
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.fromLTRB(28, 2, 0, 8),
        shape: const Border(),
        collapsedShape: const Border(),
        iconColor: subtleColor,
        collapsedIconColor: subtleColor,
        leading: Icon(
          Icons.psychology_alt_outlined,
          size: 15,
          color: accentColor,
        ),
        title: Text(
          L10n.of(context).aiThinkingHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: accentColor,
            fontSize: 12,
          ),
        ),
        children: [
          Container(
            margin: const EdgeInsets.only(left: 7),
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: subtleColor.withValues(alpha: 0.55),
                  width: 1,
                ),
              ),
            ),
            child: Opacity(
              opacity: 0.9,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolTile(ParsedToolStep step) {
    if (step.name == 'bookshelf_organize') {
      return OrganizeBookshelfStepTile(step: step);
    }
    if (step.name == 'mindmap_draw') {
      return MindmapStepTile(step: step);
    }
    if (step.name == 'study_cards') {
      return StudyCardsStepTile(step: step);
    }
    if (step.name == 'create_book_note') {
      return CreateBookNoteStepTile(step: step);
    }
    if (step.name == 'apply_book_tags') {
      return ApplyBookTagsStepTile(step: step);
    }
    return ToolStepTile(step: step);
  }

  Widget _buildCollapsibleText(String text, bool isLongMessage) {
    if (!isLongMessage) {
      return SelectableText(
        text,
        style: TextStyle(fontSize: _fontSize),
        selectionControls: MaterialTextSelectionControls(),
      );
    }

    return _CollapsibleText(text: text, fontSize: _fontSize);
  }
}

class _CollapsibleText extends StatefulWidget {
  const _CollapsibleText({required this.text, this.fontSize = 14.0});

  final String text;
  final double fontSize;

  @override
  State<_CollapsibleText> createState() => _CollapsibleTextState();
}

class _CollapsibleTextState extends State<_CollapsibleText> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_isExpanded)
          SelectableText(
            widget.text,
            style: TextStyle(fontSize: widget.fontSize),
            selectionControls: MaterialTextSelectionControls(),
          )
        else
          Stack(
            children: [
              SelectableText(
                widget.text.substring(0, 300),
                style: TextStyle(fontSize: widget.fontSize),
                selectionControls: MaterialTextSelectionControls(),
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  height: 40,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Theme.of(context)
                            .colorScheme
                            .surfaceContainer
                            .withValues(alpha: 0),
                        Theme.of(context).colorScheme.surfaceContainer,
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        TextButton(
          onPressed: () {
            setState(() {
              _isExpanded = !_isExpanded;
            });
          },
          child: Text(_isExpanded
              ? L10n.of(context).aiHintCollapse
              : L10n.of(context).aiHintExpand),
        ),
      ],
    );
  }
}
