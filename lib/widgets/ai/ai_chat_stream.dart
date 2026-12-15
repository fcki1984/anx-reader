import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/page/reading_page.dart' show epubPlayerKey;
import 'package:anx_reader/widgets/ai/personal_memory_page.dart';
import 'package:anx_reader/service/ai/section_summary.dart';
import 'package:anx_reader/widgets/ai/chapter_summary.dart';
import 'package:anx_reader/widgets/ai/reading_skill_dialog.dart';
import 'package:anx_reader/widgets/ai/reading_memory_dialog.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/widgets/ai/chat_compaction_dialog.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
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
    this.showBackButton = false,
    this.showThematicReading = false,
    this.readerBook,
    this.openDiscussions = false,
    this.currentLocator,
    this.onOpenPassage,
    this.bookId,
    this.bookTitle,
    this.initialMessage,
    this.initialSummary,
    this.summaryEntry,
    this.initialTask,
    this.chapterPrompt = false,
    this.initialImageBytes,
    this.initialQuoteContext,
    this.sendImmediate = false,
    this.quickPromptChips = const [],
    this.trailing,
    this.onCaptureCurrentPage,
  });

  final Book? readerBook;
  final bool showBackButton;
  final bool showThematicReading;
  final bool openDiscussions;
  final String? Function()? currentLocator;
  final ValueChanged<BookPassage>? onOpenPassage;
  final int? bookId;
  final String? bookTitle;
  final String? initialMessage;
  final SectionSummary? initialSummary;
  final AiChatHistoryEntry? summaryEntry;
  final AiScenario? initialTask;
  final bool chapterPrompt;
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
  AiChat? _attachedChat;
  final ScrollController _scrollController = ScrollController();

  bool get _isStreaming => ref.read(aiChatProvider.notifier).isReplying;
  bool _isNearBottom = true;
  bool _showScrollToBottom = false;

  late List<String> _suggestedPrompts;
  late List<String> _starterPrompts;
  double _fontSize = 17.0;
  Uint8List? _pendingImageBytes;
  AiReadingQuoteContext? _quoteContext;
  int? get _scopeBookId => widget.bookId ?? widget.initialQuoteContext?.bookId;
  String? get _scopeBookTitle =>
      widget.bookTitle ?? widget.initialQuoteContext?.bookTitle;
  bool _opening = false;
  Set<String> _memories = {};
  AiScenario? _templateScenario;
  AiChatHistoryEntry? get _activeHistory {
    final id = ref.read(aiChatProvider.notifier).currentSessionId;
    return id == null
        ? null
        : ref.read(aiHistoryProvider.notifier).findById(id);
  }

  bool _withSources = false;
  void showDiscussions() {
    if (!mounted) return;
    setState(() => _withSources = true);
    if (!_opening) _scaffoldKey.currentState?.openDrawer();
  }

  Future<void> resumeBookChat() async {
    if (_isStreaming) return;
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
      _pendingImageBytes = null;
      _memories = {};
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
    if (widget.chapterPrompt) _templateScenario = AiScenario.summary;
    inputController.text = widget.initialMessage ?? '';
    _withSources = widget.openDiscussions;
    _opening = _scopeBookId != null || _quoteContext != null;

    if (_opening || widget.sendImmediate) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openConversation();
      });
    }
    _suggestedPrompts = _pickSuggestedPrompts();

    _scrollController.addListener(_onScrollChanged);

    _scrollToBottom(force: true);
  }

  Future<void> openSummary(
      SectionSummary? request, AiChatHistoryEntry? entry) async {
    await ref.read(aiChatProvider.future);
    if (!mounted) return;
    final chat = ref.read(aiChatProvider.notifier);
    setState(() {
      _opening = false;
      _resetComposer();
    });
    if (entry != null) {
      final loaded = await AiHistoryStore.hydrateEntry(entry);
      if (!mounted ||
          ref.read(aiHistoryProvider.notifier).findById(entry.id) == null)
        return;
      chat.loadHistoryEntry(loaded);
    } else if (request != null) {
      chat.clear();
      _sendMessage(
          overrideMessage:
              L10n.of(context).aiSummaryRequest(request.target.title),
          scenario: AiScenario.summary,
          summary: request);
    }
    _scrollToBottom(force: true);
  }

  Future<void> _openConversation() async {
    if (widget.initialSummary != null || widget.summaryEntry != null) {
      return openSummary(widget.initialSummary, widget.summaryEntry);
    }
    final id = _scopeBookId;
    await ref.read(aiChatProvider.future);
    if (!mounted) return;
    final chat = ref.read(aiChatProvider.notifier);
    final revision = chat.revision;
    try {
      if (widget.initialTask != null) {
        _templateScenario = widget.initialTask;
        chat.clear();
      } else if (_quoteContext?.inlineTurns.isNotEmpty == true) {
        await _resumeInlineConversation();
      } else if (id != null) {
        // Read the full library, independent of the current shelf filters.
        final books = await ref.read(conversationBooksProvider.future);
        if (!mounted) return;
        final entries = ref.read(aiHistoryProvider).valueOrNull ??
            await AiHistoryStore.readHistory();
        if (!mounted || revision != chat.revision || _scopeBookId != id) return;
        final candidates = entries
            .where((e) =>
                !e.archived &&
                !e.isChapterSummary &&
                books.resolve(e)?.id == id)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        final entry = candidates.firstOrNull;
        if (entry == null) {
          chat.clear();
          _memories = {};
        } else {
          final hydrated = await AiHistoryStore.hydrateEntry(entry);
          if (!mounted || revision != chat.revision || _scopeBookId != id)
            return;
          chat.loadHistoryEntry(hydrated);
          _memories = {};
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
    _scrollController.removeListener(_onScrollChanged);
    inputController.dispose();
    _attachedChat?.flushReply();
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

  bool _scrollScheduled = false;
  void _scrollToBottom({bool force = false}) {
    if (force) _isNearBottom = true;
    if (!_isNearBottom || _scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted || !_isNearBottom || !_scrollController.hasClients) return;
      final end = _scrollController.position.maxScrollExtent;
      if (force) {
        _scrollController.animateTo(end,
            duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
      } else if (!_scrollController.position.isScrollingNotifier.value) {
        _scrollController.jumpTo(end);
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
    final hydratedEntry = await AiHistoryStore.hydrateEntry(entry);
    if (!mounted ||
        scope != _scopeBookId ||
        _scaffoldKey.currentState?.isDrawerOpen != true ||
        ref.read(aiHistoryProvider.notifier).findById(entry.id) == null) {
      return;
    }
    ref.read(aiChatProvider.notifier).loadHistoryEntry(hydratedEntry);
    setState(_resetComposer);
    _scaffoldKey.currentState?.closeDrawer();
    _scrollToBottom(force: true);
  }

  Future<void> _confirmDeleteHistory(AiChatHistoryEntry entry) async {
    final aiChatNotifier = ref.read(aiChatProvider.notifier);
    final currentSessionId = aiChatNotifier.currentSessionId;
    aiChatNotifier.markSessionDeleted(entry.id);
    if (currentSessionId == entry.id) {
      aiChatNotifier.clear();
      setState(_resetComposer);
    }
    await ref.read(aiHistoryProvider.notifier).remove(entry.id);
  }

  Future<void> _confirmClearHistory() async {
    ref.read(aiChatProvider.notifier)
      ..markAllSessionsDeleted()
      ..clear();
    setState(_resetComposer);
    await ref.read(aiHistoryProvider.notifier).clear();
  }

  // ==================== Sending & Contextual Actions ====================

  void _sendMessage({
    SectionSummary? summary,
    List<ChatMessage>? regenerateHistory,
    bool organizeCurrentNotes = false,
    String? overrideMessage,
    bool applyQuoteEnvelope = true,
    AiScenario scenario = AiScenario.chat,
  }) {
    if (_isStreaming || _opening) return;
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
    final effectiveScenario = chat.scenarioFor(
      summary != null
          ? AiScenario.summary
          : isRegenerate
              ? chat.lastScenario
              : (_templateScenario ?? scenario),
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

    if (overrideMessage == null) {
      _templateScenario = null;
      inputController.clear();
    }

    final linkedBook = _activeHistory == null
        ? null
        : ref
            .read(conversationBooksProvider)
            .valueOrNull
            ?.resolve(_activeHistory!);
    final effectiveBookId =
        activeQuote?.bookId ?? _scopeBookId ?? linkedBook?.id;
    final effectiveBookTitle = activeQuote?.bookTitle ?? _scopeBookTitle;

    // The agent may still need tools after this modal has gone away.
    final appRef =
        context.findAncestorStateOfType<ConsumerState<MyApp>>()?.ref ?? ref;
    final stream = chat.sendMessageStream(
      message,
      appRef,
      isRegenerate,
      scenario: effectiveScenario,
      summary: summary,
      organizeCurrentNotes: digest,
      allowCompaction: true,
      memoryBook: widget.readerBook ?? linkedBook,
      selectedMemories: digest || isRegenerate ? const {} : _memories,
      route: route,
      imageBytes: pendingImage,
      bookId: effectiveBookId,
      bookTitle: effectiveBookTitle,
    );

    setState(() {
      if (!isRegenerate && !digest) _memories = {};
      _pendingImageBytes = null;
      // Preserve bookId/cfi/existingNoteId metadata on quoteContext only until
      // user clears or replaces it, but clear text/image preview once sent so
      // follow-up turns don't re-quote the same passage repeatedly.
      if (_quoteContext != null && !isRegenerate) {
        _quoteContext = null;
      }
      _isNearBottom = true;
      _showScrollToBottom = false;
    });

    final done = chat.startReply(stream, route);
    final id = chat.currentSessionId;
    unawaited(done.then((_) {
      if (mounted && chat.currentSessionId == id) _resumeInlineConversation();
    }, onError: (Object error, StackTrace stack) {
      if (!mounted || chat.currentSessionId != id) return;
      final l = L10n.of(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:
            Text(error is StateError ? l.aiSessionChooseModel : l.commonFailed),
      ));
    }));
  }

  void insertChapterPrompt(String prompt) {
    if (!mounted || _isStreaming) return;
    _clearMessage();
    setState(() => _useQuickPrompt(prompt, scenario: AiScenario.summary));
  }

  void _useQuickPrompt(
    String prompt, {
    bool organizeCurrentNotes = false,
    bool sendImmediately = false,
    AiScenario scenario = AiScenario.chat,
  }) {
    if (organizeCurrentNotes) {
      _clearMessage();
      _sendMessage(
          overrideMessage: prompt,
          scenario: scenario,
          organizeCurrentNotes: true);
      return;
    }
    _templateScenario = scenario;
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

  void _resetComposer() {
    inputController.clear();
    _memories = {};
    _templateScenario = null;
    _pendingImageBytes = null;
    _quoteContext = null;
    _suggestedPrompts = _pickSuggestedPrompts();
  }

  void _clearMessage() {
    ref.read(aiChatProvider.notifier).clear();
    setState(_resetComposer);
  }

  void _editAndResendUserMessage(int index, List<ChatMessage> messages) {
    if (_isStreaming || index < 0 || index >= messages.length) return;
    final message = messages[index];
    if (message is! HumanChatMessage) return;

    final images = extractChatMessageImageBytes(message);
    setState(() {
      inputController.text = chatMessageDisplayContent(message);
      inputController.selection = TextSelection.collapsed(
        offset: inputController.text.length,
      );
      _pendingImageBytes = images.isNotEmpty ? images.first : null;
    });
  }

  Future<void> _regenerateLastMessage() async {
    if (_isStreaming) {
      return;
    }
    final messages = ref.read(aiChatProvider).value;
    if (messages == null || messages.isEmpty) {
      return;
    }

    final entry = _activeHistory;
    if (entry != null && entry.isChapterSummary && messages.length == 2) {
      final book = widget.readerBook ??
          ref.read(conversationBooksProvider).valueOrNull?.resolve(entry);
      final target =
          book == null ? null : ChapterTarget.fromEntry(entry, book.title);
      if (book == null || target == null) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).aiSummaryMissing)));
        return;
      }
      final request = await prepareChapterSummary(context, book, target);
      if (!mounted ||
          request == null ||
          _activeHistory?.id != entry.id ||
          _isStreaming) return;
      _sendMessage(
          overrideMessage: chatMessageDisplayContent(messages.first),
          summary: request,
          regenerateHistory: const [],
          applyQuoteEnvelope: false);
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

  void _cancelStreaming() => ref.read(aiChatProvider.notifier).stopReply();

  Future<void> _showFontSizeMenu(BuildContext context) async {
    final l = L10n.of(context);
    final entry = _activeHistory;
    final chat = ref.read(aiChatProvider.notifier);
    final target = entry != null &&
            entry.completed &&
            entry.messageParents.isEmpty &&
            !_isStreaming
        ? resolveAiProvider(ref.read(aiProvidersProvider), AiScenario.chat,
            override: chat.sessionRoute)
        : null;
    final compact = target != null && entry != null && target.hasValidKey
        ? ConversationCompaction(entry.id, target, entry.messages)
        : null;
    final book = widget.readerBook ??
        (entry == null
            ? null
            : ref.read(conversationBooksProvider).valueOrNull?.resolve(entry));

    final renderBox = context.findRenderObject() as RenderBox?;
    final offset = renderBox?.localToGlobal(Offset.zero) ?? Offset.zero;
    final size = renderBox?.size ?? Size.zero;

    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy + size.height,
        offset.dx + size.width,
        offset.dy + size.height + 1,
      ),
      items: [
        PopupMenuItem(
            value: 'tools',
            enabled: !_isStreaming,
            child: Text(l.settingsAiTools)),
        if (book != null)
          PopupMenuItem(
              value: 'memory',
              enabled: !_isStreaming,
              child: Text(l.readerMemory)),
        if (compact != null && compact.supported)
          PopupMenuItem(
              value: 'compact',
              child: Text(
                  compact.saved == null ? l.chatCompact : l.chatCompacted)),
        PopupMenuItem(
            value: 'role',
            enabled: !_isStreaming,
            child: Text(
                '${l.aiPersonaLabel} · ${Prefs().aiReadingPersona.label(l)}')),
        PopupMenuItem(
            value: 'prompts',
            enabled: !_isStreaming,
            child: Text(l.tryAQuickPrompt)),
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
    if (!mounted || !context.mounted || action == null || _isStreaming) return;
    if (action == 'memory' && book != null) {
      final result = await chooseReadingMemories(context, book, _memories);
      if (mounted && result != null) setState(() => _memories = result);
    } else if (action == 'compact' && compact != null) {
      final revision = chat.revision;
      await showDialog<void>(
          context: context,
          builder: (_) => ChatCompactionDialog(
              chat: compact,
              current: () =>
                  mounted &&
                  revision == chat.revision &&
                  identical(_activeHistory, entry)));
    } else if (action == 'role') {
      final persona = await showDialog<AiReadingPersona>(
          context: context,
          builder: (ctx) =>
              SimpleDialog(title: Text(l.aiPersonaLabel), children: [
                if (book != null)
                  ListTile(
                      leading: const Icon(Icons.menu_book_outlined),
                      title: Text(l.readingSkill),
                      onTap: () => showDialog<void>(
                          context: ctx,
                          builder: (_) => ReadingSkillDialog(book: book))),
                for (final p in AiReadingPersona.values)
                  ListTile(
                      leading: Icon(p.icon),
                      title: Text(p.label(l)),
                      trailing: p == Prefs().aiReadingPersona
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(ctx, p)),
              ]));
      if (mounted && persona != null)
        setState(() => Prefs().aiReadingPersona = persona);
    } else if (action == 'tools') {
      await showDialog<void>(
          context: context,
          builder: (ctx) =>
              SimpleDialog(title: Text(l.settingsAiTools), children: [
                for (final def in AiToolRegistry.definitions)
                  StatefulBuilder(
                      builder: (_, update) => SwitchListTile(
                          value: Prefs().enabledAiToolIds.contains(def.id),
                          title: Text(def.displayName(l)),
                          subtitle: Text(def.description(l)),
                          onChanged: (v) {
                            final enabled = Prefs().enabledAiToolIds.toSet();
                            if (v) {
                              enabled.add(def.id);
                            } else {
                              enabled.remove(def.id);
                            }
                            Prefs().enabledAiToolIds = enabled.toList();
                            update(() {});
                          }))
              ]));
    } else if (action == 'prompts') {
      final choice = await showDialog<AiQuickPromptChip>(
          context: context,
          builder: (ctx) =>
              SimpleDialog(title: Text(l.tryAQuickPrompt), children: [
                for (final prompt in _getQuickPrompts(context))
                  SimpleDialogOption(
                      onPressed: () => Navigator.pop(
                          ctx,
                          AiQuickPromptChip(
                              icon: Icons.chat_outlined,
                              label: prompt['label']!,
                              prompt: prompt['prompt']!)),
                      child: Text(prompt['label']!)),
                for (final chip in widget.quickPromptChips)
                  ListTile(
                      leading: Icon(chip.icon),
                      title: Text(chip.label),
                      onTap: () => Navigator.pop(ctx, chip)),
              ]));
      if (mounted && choice != null) {
        if (book != null &&
            choice.scenario == AiScenario.summary &&
            choice.label == l.settingsAiPromptSummaryTheChapter) {
          final player = epubPlayerKey.currentState;
          if (player != null &&
              player.book.id == book.id &&
              book.filePath.toLowerCase().endsWith('.epub')) {
            final targets = ChapterTarget.fromToc(ref.read(bookTocProvider));
            final match = targets.entries
                .where((e) => e.key.href == player.chapterHref)
                .firstOrNull
                ?.value;
            if (match != null) {
              final saved = ref
                  .read(aiHistoryProvider)
                  .valueOrNull
                  ?.where((e) =>
                      e.summaryNode == match.key &&
                      ConversationBooks([book]).resolve(e) != null)
                  .firstOrNull;
              if (saved != null) {
                await openSummary(null, saved);
                return;
              }
              if (!mounted) return;
              final request =
                  await prepareChapterSummary(this.context, book, match);
              if (mounted && request != null) await openSummary(request, null);
              return;
            }
          }
          if (await reviewSavedSummary(
              this.context, book, widget.currentLocator?.call())) return;
        }
        if (!mounted) return;
        setState(() {});
        if (choice.scenario == AiScenario.summary) _clearMessage();
        _useQuickPrompt(choice.prompt,
            scenario: choice.scenario,
            organizeCurrentNotes: choice.organizeCurrentNotes);
      }
    }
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

  Widget _buildQuoteContextCard(BuildContext context) {
    final quote = _quoteContext;
    if (quote == null || quote.isEmpty) return const SizedBox.shrink();
    final l10n = L10n.of(context);
    final theme = Theme.of(context);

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
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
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

    final allProviders = ref.watch(aiProvidersProvider);
    final chatState = ref.watch(aiChatProvider);
    ref.listen(aiChatProvider, (_, next) {
      if (next.hasValue) _scrollToBottom();
    });
    ref.watch(conversationBooksProvider);
    _attachedChat = ref.read(aiChatProvider.notifier);
    final chat = ref.read(aiChatProvider.notifier);
    final sessionRoute = chat.sessionRoute;
    final sending = chat.sendingRoute;
    final scenario = chat.scenarioFor(
      _templateScenario ?? AiScenario.chat,
      hasImage:
          (_pendingImageBytes ?? _quoteContext?.imageBytes)?.isNotEmpty == true,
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
            if (_memories.isNotEmpty)
              Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: InputChip(
                      label: Text('${l10n.readerMemory} · ${_memories.length}'),
                      onDeleted: () => setState(() => _memories = {}))),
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
              onChanged: (value) {
                if (value.isEmpty) _templateScenario = null;
              },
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
      if (widget.readerBook != null) return const SizedBox.shrink();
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
        leading: widget.showBackButton ? const BackButton() : null,
        titleSpacing: 4,
        title: TextButton.icon(
          icon: const Icon(Icons.forum_outlined, size: 20),
          label: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _scopeBookId == null ? l10n.aiHistoryChats : l10n.aiChat,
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
                child: Text(l10n.topicRead,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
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
            onPressed: _clearMessage,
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
          onNewTopic: () {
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
                if (active?.completed == false && !_isStreaming)
                  Text(l10n.aiReplyInterrupted,
                      style: Theme.of(context).textTheme.labelSmall),
                Expanded(
                  child: Stack(
                    children: [
                      chatState.when(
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
        final isStreaming = _isStreaming && index == messages.length - 1;
        return _buildMessageItem(message, index, messages, isStreaming);
      },
    );
  }

  Widget _buildMessageUsage(int index, AiChatHistoryEntry? history) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final usage = ref.read(aiChatProvider.notifier).usageForMessage(index) ??
        history?.usageForMessage(index);
    String amount(int? value) =>
        value?.toString() ?? l10n.aiReplyUsageUnavailable;
    Widget row(String label, String value, {bool nested = false}) => Padding(
          padding: EdgeInsets.only(left: nested ? 12 : 0, top: 3, bottom: 3),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                  child: Text(label,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: nested
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurface,
                      ))),
              const SizedBox(width: 8),
              Flexible(
                  child: Text(value,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodyMedium)),
            ],
          ),
        );
    final total = usage?.inputTokens != null && usage?.outputTokens != null
        ? usage!.inputTokens! + usage.outputTokens!
        : null;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        children: [
          row(l10n.aiReplyInput, amount(usage?.inputTokens)),
          row(l10n.aiReplyCacheHit, amount(usage?.cacheReadTokens),
              nested: true),
          row(l10n.aiReplyOutput, amount(usage?.outputTokens)),
          const Divider(height: 12),
          row(l10n.aiReplyTotal, amount(total)),
          const SizedBox(height: 3),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(l10n.aiReplyUsageCacheIncluded,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ),
        ],
      ),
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
                    : Theme.of(context).colorScheme.surfaceContainerLow,
                border: isUser
                    ? null
                    : Border.all(
                        color: Theme.of(context).colorScheme.outlineVariant),
                borderRadius: BorderRadius.only(
                  topLeft: isUser ? const Radius.circular(18) : Radius.zero,
                  topRight: isUser ? Radius.zero : const Radius.circular(18),
                  bottomLeft: isUser ? Radius.zero : const Radius.circular(18),
                  bottomRight: isUser ? const Radius.circular(18) : Radius.zero,
                ),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Column(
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
                                  ? await ref
                                      .read(conversationBooksProvider.future)
                                  : ConversationBooks([book]);
                              return catalog.resolve(saved);
                            },
                            onOpen: widget.onOpenPassage),
                        if (index == 1 && !_isStreaming)
                          if (TopicRecord.fromChat(saved) case final record?)
                            TextButton.icon(
                              icon: const Icon(Icons.library_books_outlined),
                              label: Text(L10n.of(context).topicContinue),
                              onPressed: () =>
                                  Navigator.of(context, rootNavigator: true)
                                      .push(MaterialPageRoute<void>(
                                          builder: (_) => ThematicReadingPage(
                                              record: record, fromChat: true))),
                            ),
                      ],
                      if (isUser && !_isStreaming)
                        Wrap(alignment: WrapAlignment.end, children: [
                          if (content.trim().isNotEmpty)
                            TextButton.icon(
                                icon: const Icon(Icons.lightbulb_outline,
                                    size: 14),
                                label: Text(l10n.aiRemember,
                                    style:
                                        Theme.of(context).textTheme.labelSmall),
                                onPressed: () => editPersonalMemory(context,
                                    initial: content,
                                    source: saved?.displayTitle)),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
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
                        ]),
                      if (!isUser && !isStreaming) ...[
                        if (isLastAssistant &&
                            ref.read(aiChatProvider.notifier).memoryCount > 0)
                          TextButton(
                              onPressed: () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                      builder: (_) =>
                                          const PersonalMemoryPage())),
                              child: Text(l10n.aiMemoryActive(ref
                                  .read(aiChatProvider.notifier)
                                  .memoryCount))),
                        const Divider(height: 17),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            IconButton(
                              tooltip: l10n.commonCopy,
                              visualDensity: VisualDensity.compact,
                              onPressed: () => _copyMessageContent(content),
                              icon: const Icon(Icons.copy_outlined, size: 19),
                            ),
                            IconButton(
                              tooltip: l10n.aiSaveToNote,
                              visualDensity: VisualDensity.compact,
                              onPressed: () =>
                                  _saveAssistantReplyToNote(content),
                              icon: const Icon(Icons.bookmark_add_outlined,
                                  size: 19),
                            ),
                            if (isLastAssistant)
                              IconButton(
                                tooltip: l10n.aiRegenerate,
                                visualDensity: VisualDensity.compact,
                                onPressed: _regenerateLastMessage,
                                icon: const Icon(Icons.refresh, size: 19),
                              ),
                            IconButton(
                              tooltip: l10n.aiReplyUsage,
                              visualDensity: VisualDensity.compact,
                              onPressed: () {
                                final panel = _buildMessageUsage(index, saved);
                                showDialog<void>(
                                    context: context,
                                    builder: (context) => AlertDialog(
                                        title: Row(children: [
                                          Expanded(
                                              child: Text(l10n.aiReplyUsage)),
                                          const CloseButton()
                                        ]),
                                        scrollable: true,
                                        insetPadding: const EdgeInsets.all(16),
                                        contentPadding:
                                            const EdgeInsets.fromLTRB(
                                                12, 4, 12, 16),
                                        content: panel));
                              },
                              icon: const Icon(Icons.info_outline, size: 19),
                            ),
                            PopupMenuButton<String>(
                              tooltip: l10n.more,
                              icon: const Icon(Icons.more_horiz, size: 19),
                              onSelected: (action) {
                                if (action == 'copy') {
                                  _copyMessageContent(content);
                                } else if (action == 'save') {
                                  _saveAssistantReplyToNote(content);
                                } else if (action == 'regenerate') {
                                  _regenerateLastMessage();
                                }
                              },
                              itemBuilder: (context) => [
                                PopupMenuItem(
                                    value: 'copy',
                                    child: Text(l10n.commonCopy)),
                                PopupMenuItem(
                                    value: 'save',
                                    child: Text(l10n.aiSaveToNote)),
                                if (isLastAssistant)
                                  PopupMenuItem(
                                      value: 'regenerate',
                                      child: Text(l10n.aiRegenerate)),
                              ],
                            ),
                          ],
                        ),
                        if (isLastAssistant &&
                            Prefs().aiShowFollowUpSuggestions &&
                            parsed.followUpSuggestions.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            l10n.aiFollowUpTitle,
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(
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
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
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
