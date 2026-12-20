import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:anx_reader/widgets/markdown/message_input.dart';
import 'package:anx_reader/service/ai/chat_image_target.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/interactive_reply.dart'
    show replyCitationNumbers;
import 'package:anx_reader/widgets/ai/interactive_reply.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/widgets/ai/chat_citation_picker.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'dart:convert';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/widgets/ai/personal_memory_page.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:anx_reader/widgets/ai/reading_memory_dialog.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/widgets/ai/chat_compaction_dialog.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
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
import 'package:anx_reader/widgets/markdown/markdown_input.dart';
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
    this.readerBook,
    this.onOpenPassage,
    this.bookId,
    this.bookTitle,
    this.initialMessage,
    this.initialImageBytes,
    this.initialQuoteContext,
    this.sendImmediate = false,
    this.trailing,
    this.onCaptureCurrentPage,
  });

  final Book? readerBook;
  final bool showBackButton;
  final ValueChanged<BookPassage>? onOpenPassage;
  final int? bookId;
  final String? bookTitle;
  final String? initialMessage;
  final Uint8List? initialImageBytes;
  final AiReadingQuoteContext? initialQuoteContext;
  final bool sendImmediate;
  final List<Widget>? trailing;
  final Future<Uint8List?> Function()? onCaptureCurrentPage;

  @override
  ConsumerState<AiChatStream> createState() => AiChatStreamState();
}

class AiChatStreamState extends ConsumerState<AiChatStream> {
  final inputController = MarkdownInputController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  AiChat? _attachedChat;
  final ScrollController _scrollController =
      ScrollController(keepScrollOffset: false);

  bool get _isStreaming => ref.read(aiChatProvider.notifier).isReplying;
  int _selection = 0;
  final _drafts = <String,
      ({
    double offset,
    TextEditingValue input,
    Uint8List? image,
    AiReadingQuoteContext? quote,
    Set<String> memories,
    ChatSelection references,
  })>{};
  final _showScrollToBottom = ValueNotifier(false);

  double _fontSize = 17.0;
  Uint8List? _pendingImageBytes;
  AiReadingQuoteContext? _quoteContext;
  int? get _scopeBookId => widget.bookId ?? widget.initialQuoteContext?.bookId;
  String? _resumeKey;

  // An empty value records an explicit new topic without creating a history
  // entry. Background completions must never move this per-edition cursor.
  void _rememberTopic(String id) {
    final key = _resumeKey;
    if (key != null && Prefs().prefs.getString(key) != id) {
      unawaited(Prefs().prefs.setString(key, id));
    }
  }

  String? get _scopeBookTitle =>
      widget.bookTitle ?? widget.initialQuoteContext?.bookTitle;
  bool _opening = false;
  Set<String> _memories = {};
  static const ChatSelection _emptyReferences = (items: [], pinned: {});
  ChatSelection _references = _emptyReferences;

  Future<void> _addReferences() async {
    final chat = ref.read(aiChatProvider.notifier);
    final id = chat.currentSessionId;
    final history = ref.read(aiHistoryProvider).valueOrNull ??
        await AiHistoryStore.readHistory();
    if (!mounted || id != chat.currentSessionId) return;
    final picked = await showModalBottomSheet<ChatSelection>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (context) => CitationPicker(
        history: history,
        initial: _references,
        alreadyPinned: ChatPins(id)
            .resolve(ref.read(aiChatProvider).valueOrNull ?? const [])
            .map((e) => e.id)
            .toSet(),
      ),
    );
    if (!mounted || picked == null || chat.currentSessionId != id) return;
    setState(() => _references = picked);
  }

  Widget _referenceChips(List<ChatCitation> saved) {
    final l = L10n.of(context);
    final id = ref.read(aiChatProvider.notifier).currentSessionId;
    Widget chip(ChatCitation item, bool sent) {
      final pinned = sent || _references.pinned.contains(item.id);
      return Padding(
          padding: const EdgeInsets.only(right: 5),
          child: InputChip(
              avatar: Icon(
                  pinned ? Icons.push_pin_outlined : Icons.format_quote,
                  size: 16),
              label: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 170),
                  child: Text(item.label,
                      maxLines: 1, overflow: TextOverflow.ellipsis)),
              onPressed: () => previewCitation(context, item),
              deleteButtonTooltipMessage:
                  sent ? l.chatCiteUnpin : l.commonRemove,
              onDeleted: _isStreaming
                  ? null
                  : () {
                      if (sent) {
                        final pins = ChatPins(id);
                        unawaited(pins.update(pins.ids..remove(item.id)));
                        setState(() {});
                      } else {
                        setState(() => _references = (
                              items: _references.items
                                  .where((e) => e.id != item.id)
                                  .toList(),
                              pinned: {..._references.pinned}..remove(item.id)
                            ));
                      }
                    }));
    }

    return Align(
        alignment: AlignmentDirectional.centerStart,
        child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final item in saved) chip(item, true),
              for (final item in _references.items) chip(item, false),
            ])));
  }

  AiChatHistoryEntry? get _activeHistory {
    final id = ref.read(aiChatProvider.notifier).currentSessionId;
    return id == null
        ? null
        : ref.read(aiHistoryProvider.notifier).findById(id);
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
  }

  @override
  void initState() {
    super.initState();
    _fontSize = Prefs().aiChatFontSize;
    _quoteContext = (widget.initialQuoteContext != null &&
            !widget.initialQuoteContext!.isEmpty)
        ? widget.initialQuoteContext
        : null;
    _pendingImageBytes =
        widget.initialImageBytes ?? widget.initialQuoteContext?.imageBytes;
    inputController.text = widget.initialMessage ?? '';
    _opening = _scopeBookId != null || _quoteContext != null;

    if (_opening || widget.sendImmediate) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openConversation();
      });
    }

    _scrollController.addListener(_onScrollChanged);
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
        final book = books.byId(id);
        _resumeKey = book == null
            ? null
            : 'localReadingCache.lastChat.${cacheBookHash(book)}';
        final preferred =
            _resumeKey == null ? null : Prefs().prefs.getString(_resumeKey!);
        final entry = preferred == ''
            ? null
            : candidates.where((e) => e.id == preferred).firstOrNull ??
                candidates.firstOrNull;
        if (entry == null) {
          chat.clear();
          _memories = {};
        } else {
          final hydrated = entry.messages.any(hasChatMessageImages)
              ? await AiHistoryStore.hydrateEntry(entry)
              : entry;
          if (!mounted || revision != chat.revision || _scopeBookId != id) {
            return;
          }
          chat.loadHistoryEntry(hydrated);
          _rememberTopic(entry.id);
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
    if (widget.sendImmediate) _sendMessage();
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    _showScrollToBottom.value = pos.pixels > 96 && pos.maxScrollExtent > 180;
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScrollChanged);
    _showScrollToBottom.dispose();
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

  void _scrollToBottom() {
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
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
    final selection = ++_selection;
    _scaffoldKey.currentState?.closeDrawer();
    final chat = ref.read(aiChatProvider.notifier);
    final current = chat.currentSessionId;
    if (current == entry.id) return;
    final revision = chat.revision;
    final history = ref.read(aiHistoryProvider.notifier);
    final saved = history.findById(entry.id);
    if (saved == null) return;
    AiChatHistoryEntry target = saved;
    while (target.messages.any(hasChatMessageImages)) {
      final hydrated = await AiHistoryStore.hydrateEntry(target);
      if (!mounted ||
          selection != _selection ||
          scope != _scopeBookId ||
          chat.revision != revision ||
          chat.currentSessionId != current) {
        return;
      }
      final latest = history.findById(entry.id);
      if (latest == null) return;
      if (identical(latest, target)) {
        target = hydrated;
        break;
      }
      // A background checkpoint may have replaced the snapshot. Reuse
      // decoded images as long as their message positions still match.
      final messages = List<ChatMessage>.of(latest.messages);
      var i = 0;
      for (; i < messages.length; i++) {
        if (!hasChatMessageImages(messages[i])) continue;
        if (i >= target.messages.length ||
            latest.messageHash(i) != target.messageHash(i)) {
          break;
        }
        messages[i] = hydrated.messages[i];
      }
      target = latest;
      if (i == messages.length) {
        target = latest.copyWith(messages: messages);
        break;
      }
    }

    if (current != null && history.findById(current) != null) {
      _drafts[current] = (
        offset: _scrollController.hasClients ? _scrollController.offset : 0,
        input: inputController.sourceValue,
        image: _pendingImageBytes,
        quote: _quoteContext,
        memories: _memories,
        references: _references,
      );
    }
    chat.loadHistoryEntry(target);
    if (!target.archived) _rememberTopic(target.id);
    final draft = _drafts.remove(target.id);
    setState(() {
      _resetComposer();
      if (draft != null) {
        inputController.sourceValue = draft.input;
        _pendingImageBytes = draft.image;
        _quoteContext = draft.quote;
        _memories = draft.memories;
        _references = draft.references;
      }
    });
    if (draft != null && draft.offset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            selection != _selection ||
            chat.currentSessionId != entry.id ||
            !_scrollController.hasClients) {
          return;
        }
        _scrollController.jumpTo(
            draft.offset.clamp(0, _scrollController.position.maxScrollExtent));
      });
    }
  }

  Future<void> _confirmDeleteHistory(AiChatHistoryEntry entry) async {
    final aiChatNotifier = ref.read(aiChatProvider.notifier);
    final currentSessionId = aiChatNotifier.currentSessionId;
    _drafts.remove(entry.id);
    aiChatNotifier.markSessionDeleted(entry.id);
    if (currentSessionId == entry.id) {
      aiChatNotifier.clear();
      setState(_resetComposer);
    }
    await ref.read(aiHistoryProvider.notifier).remove(entry.id);
  }

  Future<void> _confirmClearHistory() async {
    _drafts.clear();
    ref.read(aiChatProvider.notifier)
      ..markAllSessionsDeleted()
      ..clear();
    setState(_resetComposer);
    await ref.read(aiHistoryProvider.notifier).clear();
  }

  // ==================== Sending & Contextual Actions ====================

  Future<void> _sendMessage({
    List<ChatMessage>? regenerateHistory,
    String? overrideMessage,
    bool applyQuoteEnvelope = true,
  }) async {
    if (_isStreaming || _opening) return;
    final isRegenerate = regenerateHistory != null;
    final rawInput = (overrideMessage ?? inputController.text).trim();
    final activeQuote = _quoteContext;
    final references = isRegenerate ? _emptyReferences : _references;
    final pendingImage =
        _pendingImageBytes ?? (isRegenerate ? null : activeQuote?.imageBytes);

    if (rawInput.isEmpty &&
        references.items.isEmpty &&
        (pendingImage == null || pendingImage.isEmpty) &&
        (activeQuote == null || !activeQuote.hasText)) {
      return;
    }

    final chat = ref.read(aiChatProvider.notifier);
    const effectiveScenario = AiScenario.chat;
    if (!isAiScenarioEnabled(effectiveScenario)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(L10n.of(context).aiSceneOff)));
      return;
    }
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
    final draft = inputController.sourceValue;
    if (pendingImage != null && pendingImage.isNotEmpty) {
      final target = ChatImageTarget(provider);
      final l = L10n.of(context);
      if (target.textOnly) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.aiImageUnsupported)));
        return;
      }
      if (target.needsConsent) {
        final revision = chat.revision;
        final host = Uri.tryParse(provider.url)?.host ?? '';
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: Text(l.aiConfirmImageTarget),
            content: Text(
                '${provider.title} · ${provider.model}\n$host\n\n${l.aiImageInChat}'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(l.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(l.commonConfirm)),
            ],
          ),
        );
        if (!mounted ||
            confirmed != true ||
            _isStreaming ||
            _opening ||
            chat.revision != revision ||
            inputController.text != draft.text ||
            _quoteContext != activeQuote ||
            !identical(
                pendingImage, _pendingImageBytes ?? _quoteContext?.imageBytes))
          return;
        final current = resolveAiProvider(
            ref.read(aiProvidersProvider), effectiveScenario,
            override: chat.sessionRoute);
        if (current?.id != provider.id ||
            current?.model != provider.model ||
            current?.url != provider.url ||
            !isAiScenarioEnabled(effectiveScenario)) return;
        unawaited(target.allow());
      }
    }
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
      message = rawInput.isNotEmpty
          ? rawInput
          : references.items.isNotEmpty
              ? L10n.of(context).chatCiteQuestion
              : L10n.of(context).aiAttachedImage;
    }
    if (references.items.isNotEmpty) {
      message = ChatCitation.attach(message, references.items);
      if (references.pinned.isNotEmpty) {
        final pins = ChatPins(chat.ensureSessionId());
        unawaited(pins.update({...pins.ids, ...references.pinned}));
      }
    }

    if (overrideMessage == null) {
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
      allowCompaction: true,
      memoryBook: widget.readerBook ?? linkedBook,
      selectedMemories: isRegenerate ? const {} : _memories,
      route: route,
      imageBytes: pendingImage,
      bookId: effectiveBookId,
      bookTitle: effectiveBookTitle,
    );

    setState(() {
      if (!isRegenerate) {
        _memories = {};
        _references = _emptyReferences;
      }
      _pendingImageBytes = null;
      // Preserve bookId/cfi/existingNoteId metadata on quoteContext only until
      // user clears or replaces it, but clear text/image preview once sent so
      // follow-up turns don't re-quote the same passage repeatedly.
      if (_quoteContext != null && !isRegenerate) {
        _quoteContext = null;
      }
    });
    _scrollToBottom();

    final done = chat.startReply(stream, route);
    final id = chat.currentSessionId;
    if (id != null) _rememberTopic(id);
    unawaited(done.then((_) {
      if (mounted && chat.currentSessionId == id) _resumeInlineConversation();
    }, onError: (Object error, StackTrace stack) {
      if (!mounted || chat.currentSessionId != id) return;
      if (pendingImage != null &&
          inputController.text.isEmpty &&
          _pendingImageBytes == null &&
          _quoteContext == null &&
          _references.items.isEmpty &&
          _memories.isEmpty) {
        setState(() {
          inputController.sourceValue = draft;
          _pendingImageBytes = pendingImage;
          _quoteContext = activeQuote;
          _references = references;
        });
      }
      final l = L10n.of(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(error is AiContextTooLong
            ? l.aiContextTooLong
            : pendingImage != null
                ? l.aiChatImageFailed
                : error is StateError
                    ? l.aiSessionChooseModel
                    : l.commonFailed),
      ));
    }));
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
    _references = _emptyReferences;
    inputController.clear();
    _showScrollToBottom.value = false;
    _memories = {};
    _pendingImageBytes = null;
    _quoteContext = null;
  }

  void _clearMessage() {
    ref.read(aiChatProvider.notifier).clear();
    _rememberTopic('');
    setState(_resetComposer);
  }

  bool _missingImage(HumanChatMessage message, List<Uint8List> images) {
    if (images.isNotEmpty || !hasChatMessageImages(message)) return false;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).aiChatImageMissing)));
    return true;
  }

  void _editAndResendUserMessage(int index, List<ChatMessage> messages) {
    if (_isStreaming || index < 0 || index >= messages.length) return;
    final message = messages[index];
    if (message is! HumanChatMessage) return;

    final images = extractChatMessageImageBytes(message);
    if (_missingImage(message, images)) return;
    setState(() {
      inputController.text = chatMessageDisplayContent(message);
      inputController.selection = TextSelection.collapsed(
        offset: inputController.value.text.length,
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

    for (int i = messages.length - 1; i >= 0; i--) {
      final message = messages[i];
      if (message is HumanChatMessage) {
        final history = messages.take(i).toList(growable: false);
        final images = extractChatMessageImageBytes(message);
        if (_missingImage(message, images)) return;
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
        PopupMenuItem(value: 'globalMemory', child: Text(l.aiPersonalMemory)),
        if (book != null && ReadingMemory.hasLegacyEntries)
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
                '${l.aiSessionRole} · ${SessionRole(chat.currentSessionId).label(l)}')),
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
    if (action == 'globalMemory') {
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const PersonalMemoryPage()));
    } else if (action == 'memory' && book != null) {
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
      final roles = {
        '': '${l.aiSessionDefaultRole} · ${CompanionCatalog.roleLabel(l)}',
        for (final preset in AiReadingPersona.values)
          preset.code: preset.label(l),
        for (final item in CompanionCatalog.items(skill: false))
          item.id: item.name,
      };
      final current = SessionRole(chat.currentSessionId).selection;
      final revision = chat.revision;
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text(l.aiSessionRole),
          children: [
            for (final role in roles.entries)
              ListTile(
                title: Text(role.value),
                trailing:
                    role.key == (roles.containsKey(current) ? current : '')
                        ? const Icon(Icons.check)
                        : null,
                onTap: () => Navigator.pop(ctx, role.key),
              ),
          ],
        ),
      );
      if (!mounted || choice == null || revision != chat.revision) return;
      await SessionRole(chat.ensureSessionId())
          .select(choice.isEmpty ? null : choice);
      if (mounted) setState(() {});
    } else if (action == 'tools') {
      await _showTools();
    }
  }

  Future<void> _showTools() async {
    final chat = ref.read(aiChatProvider.notifier);
    final settings = SessionTools(chat.ensureSessionId());
    final l = L10n.of(context);
    final allowed = Prefs().enabledAiToolIds.toSet();
    await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
            builder: (ctx, refresh) => SimpleDialog(
                  title: Text(l.chatTurnTools),
                  children: [
                    Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(l.chatLocalToolsHint,
                            style: Theme.of(ctx).textTheme.bodyMedium)),
                    if (!settings.followsGlobal)
                      TextButton.icon(
                          icon: const Icon(Icons.restore),
                          label: Text(l.chatFollowGlobalTools),
                          onPressed: () async {
                            await settings.followGlobal();
                            if (ctx.mounted) refresh(() {});
                          }),
                    SwitchListTile(
                        key: const ValueKey('chat-all-tools'),
                        title: Text(l.chatUseTools),
                        value: !settings.allOff,
                        onChanged: (v) async {
                          await settings.setAllOff(!v);
                          if (ctx.mounted) refresh(() {});
                        }),
                    const Divider(),
                    for (final def in AiToolRegistry.definitions)
                      if (allowed.contains(def.id))
                        SwitchListTile(
                            value: settings.enabled.contains(def.id),
                            title: Text(def.displayName(l)),
                            subtitle: Text(def.description(l)),
                            onChanged: settings.allOff
                                ? null
                                : (v) async {
                                    await settings.setEnabled(def.id, v);
                                    if (ctx.mounted) refresh(() {});
                                  }),
                  ],
                )));
    if (mounted) setState(() {});
  }

  Future<void> _toggleWeb() async {
    if (!TavilySettings.load().available) {
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const TavilySearchPage()));
    } else {
      final settings =
          SessionTools(ref.read(aiChatProvider.notifier).ensureSessionId());
      await settings.setWeb(!settings.web);
      if (mounted && settings.web && SearchAgent.web.provider == null) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).webAgentUnavailable)));
      }
    }
    if (mounted) setState(() {});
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
    ChatMeasurement.record?.call('shell');
    final l10n = L10n.of(context);

    final allProviders = ref.watch(aiProvidersProvider);
    final chat = ref.watch(aiChatProvider.notifier);
    // While a reply grows, only its final row needs the token updates.
    // Keep the surrounding controls in sync with session and job changes.
    ref.watch(aiChatProvider.select((state) => (
          chat.currentSessionId,
          chat.sessionRoute,
          chat.sendingRoute,
          state.valueOrNull?.length,
          chat.isReplying ? null : state,
        )));
    final chatState = ref.read(aiChatProvider);
    ref.watch(conversationBooksProvider);
    _attachedChat = chat;
    final pinnedReferences = ChatPins(chat.currentSessionId)
        .resolve(chatState.valueOrNull ?? const []);
    final sessionRoute = chat.sessionRoute;
    final sending = chat.sendingRoute;
    final turnTools = SessionTools(chat.currentSessionId);
    const scenario = AiScenario.chat;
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
            if (pinnedReferences.isNotEmpty || _references.items.isNotEmpty)
              _referenceChips(pinnedReferences),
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
            MessageInput(
              controller: inputController,
              onSend: _sendMessage,
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.aiHintInputPlaceholder,
                border: InputBorder.none,
              ),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(child: aiService),
                IconButton(
                  key: const ValueKey('chat-add-references'),
                  tooltip: l10n.chatCite,
                  icon: const Icon(Icons.format_quote_outlined, size: 20),
                  visualDensity: VisualDensity.compact,
                  onPressed: _isStreaming ? null : _addReferences,
                ),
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
                    key: const ValueKey('chat-web-search'),
                    tooltip: turnTools.web ? l10n.chatWebOn : l10n.chatWebOff,
                    isSelected: turnTools.web,
                    visualDensity: VisualDensity.compact,
                    selectedIcon: Icon(Icons.public,
                        color: Theme.of(context).colorScheme.primary),
                    icon: const Icon(Icons.public_off_outlined, size: 20),
                    onPressed: _isStreaming ? null : _toggleWeb),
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
        centerTitle: true,
        leadingWidth: widget.showBackButton ? 96 : 48,
        leading: Row(children: [
          if (widget.showBackButton) const BackButton(),
          IconButton(
              tooltip: l10n.aiHistoryChats,
              icon: const Icon(Icons.forum_outlined, size: 21),
              onPressed: () => _scaffoldKey.currentState?.openDrawer()),
        ]),
        titleSpacing: 0,
        title: InkWell(
            onTap: () => _scaffoldKey.currentState?.openDrawer(),
            child: Text(
              topic.isNotEmpty
                  ? topic
                  : (_scopeBookId == null ? l10n.aiHistoryChats : l10n.aiChat),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            )),
        actions: [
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
        if (open) _selection++;
      },
      drawer: Drawer(
        child: ConversationDrawer(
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
                            return const SizedBox.shrink();
                          }

                          return _buildMessageList(messages);
                        },
                        loading: () =>
                            Skeletonizer.zone(child: Bone.multiText()),
                        error: (error, stack) =>
                            Center(child: Text('error: $error')),
                      ),
                      Positioned(
                        right: 12,
                        bottom: 12,
                        child: ValueListenableBuilder<bool>(
                          valueListenable: _showScrollToBottom,
                          builder: (_, show, button) =>
                              show ? button! : const SizedBox.shrink(),
                          child: FloatingActionButton.small(
                            heroTag: null,
                            onPressed: _scrollToBottom,
                            child: const Icon(Icons.arrow_downward, size: 18),
                          ),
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
    final lastAssistant = messages.lastIndexWhere((m) => m is AIChatMessage);
    // Offset zero is the latest turn. Opening even a long transcript only
    // lays out the visible tail, and each topic has its own reading position.
    return Align(
      alignment: Alignment.topCenter,
      child: ListView.builder(
        key: ValueKey(ref.read(aiChatProvider.notifier).currentSessionId),
        controller: _scrollController,
        reverse: true,
        shrinkWrap: true,
        itemCount: messages.length,
        itemBuilder: (context, row) {
          final index = messages.length - 1 - row;
          if (row == 0) {
            return Consumer(
              key: ValueKey(index),
              builder: (context, ref, _) {
                final live = ref.watch(aiChatProvider).valueOrNull;
                if (live == null || live.length != messages.length) {
                  return const SizedBox.shrink();
                }
                return _buildMessageItem(live.last, index, live, _isStreaming,
                    isLastAssistant: true);
              },
            );
          }
          return KeyedSubtree(
            key: ValueKey(index),
            child: _buildMessageItem(messages[index], index, messages, false,
                isLastAssistant: index == lastAssistant),
          );
        },
      ),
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
          row(
              l10n.aiReplyCacheHit,
              usage?.cacheHitPercent == null
                  ? amount(usage?.cacheReadTokens)
                  : '${amount(usage?.cacheReadTokens)} · ${usage!.cacheHitPercent}%',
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

  // Cached only for the lifetime of the immutable message. New stream chunks
  // replace the last message, while earlier replies retain their parsed tools.
  final _parsedReplies = Expando<ParsedReasoning>();

  Widget _buildMessageItem(
    ChatMessage message,
    int index,
    List<ChatMessage> allMessages,
    bool isStreaming, {
    required bool isLastAssistant,
  }) {
    ChatMeasurement.record
        ?.call('row', index: index, length: allMessages.length);
    final l10n = L10n.of(context);
    final saved = _activeHistory;
    final content = chatMessageDisplayContent(message);
    if (message is HumanChatMessage) {
      final time = saved?.sentAt[index];
      final colors = Theme.of(context).colorScheme;
      final images = extractChatMessageImageBytes(message);
      return Padding(
          padding: const EdgeInsets.only(right: 12),
          child: LayoutBuilder(builder: (context, bounds) {
            return Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: bounds.maxWidth * 0.86),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Container(
                      key: ValueKey('user-bubble-$index'),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 15, vertical: 11),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final bytes in images)
                            Padding(
                              padding: EdgeInsets.only(
                                  bottom: content.isEmpty ? 0 : 8),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                      maxHeight: 180, maxWidth: 260),
                                  child:
                                      Image.memory(bytes, fit: BoxFit.contain),
                                ),
                              ),
                            ),
                          if (content.isNotEmpty)
                            _buildCollapsibleText(
                                content, content.length > 300),
                        ],
                      ),
                    ),
                    SizedBox(
                      height: 36,
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (time != null)
                          Text(
                            MaterialLocalizations.of(context).formatTimeOfDay(
                              TimeOfDay.fromDateTime(
                                  DateTime.fromMillisecondsSinceEpoch(time)),
                              alwaysUse24HourFormat: true,
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: colors.onSurfaceVariant),
                          ),
                        if (!_isStreaming)
                          IconButton(
                            tooltip: l10n.aiEditAndResend,
                            color: colors.onSurfaceVariant,
                            visualDensity: VisualDensity.compact,
                            onPressed: () =>
                                _editAndResendUserMessage(index, allMessages),
                            icon: const Icon(Icons.edit_outlined, size: 16),
                          ),
                      ]),
                    ),
                  ],
                ),
              ),
            );
          }));
    }
    final evidence = !isStreaming &&
            saved != null &&
            index < saved.messages.length &&
            chatMessageDisplayContent(saved.messages[index]) == content
        ? saved.evidence[index]
        : null;
    Future<Book?> resolveBook() async {
      if (saved == null) return null;
      final book = widget.readerBook;
      final catalog = book == null
          ? await ref.read(conversationBooksProvider.future)
          : ConversationBooks([book]);
      return catalog.resolve(saved);
    }

    final usedMemoryIds = ref.read(aiChatProvider.notifier).usedMemories;
    final parsed = _parsedReplies[message] ??= parseReasoningContent(content);
    final citedNumbers = <int>{
      if (!isStreaming && (evidence != null || saved?.bookId != null))
        for (final entry in parsed.answerTimeline)
          if (entry.text case final text?) ...replyCitationNumbers(text),
    };
    final missingNumbers = citedNumbers.difference({
      for (final c in evidence?.citations ?? const <BookCitation>[]) c.number
    });
    final suggestions = !isLastAssistant || isStreaming
        ? const <String>[]
        : getAiRoute(AiScenario.followUp) == null
            ? parsed.followUpSuggestions
            : ref
                .read(aiChatProvider.notifier)
                .suggestionsFor(message.contentAsString);

    return Padding(
      padding: EdgeInsets.only(
        bottom: 8.0,
        right: 8.0,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(width: 8),
          Flexible(
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerLow,
                border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant),
                borderRadius: const BorderRadius.only(
                    topRight: Radius.circular(18),
                    bottomLeft: Radius.circular(18)),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildAssistantTimeline(
                          parsed, isStreaming, evidence, resolveBook),
                      if (missingNumbers.isNotEmpty)
                        Text(
                          '${missingNumbers.map((n) => '[$n]').join(' ')} ${l10n.aiReplySourceMissing}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      if (evidence != null)
                        BookEvidenceView(
                            evidence: evidence,
                            citedNumbers: citedNumbers,
                            book: resolveBook,
                            onOpen: widget.onOpenPassage),
                      if (!isStreaming) ...[
                        if (isLastAssistant && usedMemoryIds.isNotEmpty)
                          TextButton(
                              onPressed: () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                      builder: (_) => PersonalMemoryPage(
                                          usedIds: usedMemoryIds))),
                              child: Text(
                                  l10n.aiMemoryActive(usedMemoryIds.length))),
                        const Divider(height: 7),
                        Wrap(
                          spacing: 4,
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
                          ],
                        ),
                        if (isLastAssistant &&
                            Prefs().aiShowFollowUpSuggestions &&
                            suggestions.isNotEmpty) ...[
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
                              for (final question in suggestions)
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
    if (copyText.isEmpty &&
        parsed.toolSteps.any((s) => s.name == VisualizationTool.id)) {
      return reasoningContentToPlainText(fallback);
    }
    if (copyText.isEmpty) {
      return extractFollowUpSuggestions(fallback).cleanedContent;
    }
    return copyText;
  }

  void _quoteSelection(String text) {
    final item = ChatCitation(L10n.of(context).chatCiteChats, text);
    if (_references.items.any((entry) => entry.id == item.id)) return;
    setState(() => _references =
        (items: [..._references.items, item], pinned: _references.pinned));
  }

  Widget _buildAssistantTimeline(ParsedReasoning parsed, bool isStreaming,
      BookEvidence? evidence, Future<Book?> Function() resolveBook) {
    if (parsed.timeline.isEmpty) {
      return isStreaming
          ? Skeletonizer.zone(child: Bone.multiText())
          : const SizedBox.shrink();
    }

    final reasoningWidgets = _buildTimelineWidgets(
      parsed.reasoningTimeline,
      fontSize: (_fontSize - 1).clamp(11.0, _fontSize).toDouble(),
    );
    final sources = {
      for (final c in evidence?.citations ?? const <BookCitation>[])
        c.number: c,
    };
    void preview(int number) {
      final source = sources[number];
      if (source != null && !source.isNote && source.source != null) {
        TopicCitationButton.preview(context, ref, source);
      } else if (source != null) {
        BookEvidenceView.preview(context, source,
            book: resolveBook, onOpen: widget.onOpenPassage);
      }
    }

    final id = ref.read(aiChatProvider.notifier).currentSessionId;
    final answerWidgets = _buildTimelineWidgets(
      parsed.answerTimeline,
      fontSize: _fontSize,
      visualization: (step) => VisualizationStepTile(
        step: step,
        sessionId: id,
        citationNumbers: sources.keys.toSet(),
        onCite: preview,
        onDraft: (draft) {
          if (!mounted ||
              id != ref.read(aiChatProvider.notifier).currentSessionId ||
              !SessionTools(id).enabled.contains(VisualizationTool.id)) {
            return;
          }
          final existing = inputController.text;
          final text = existing.isEmpty ? draft : '$existing\n$draft';
          inputController.sourceValue = TextEditingValue(
              text: text,
              selection: TextSelection.collapsed(offset: text.length));
          inputController.onMarkdownChanged?.call(text);
        },
      ),
      answer: (text) => InteractiveReply(
        data: text,
        fontSize: _fontSize,
        isStreaming: isStreaming,
        onPick: _quoteSelection,
        citationNumbers: sources.keys.toSet(),
        onCite: preview,
      ),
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
    Widget Function(String)? answer,
    Widget Function(ParsedToolStep)? visualization,
  }) {
    final widgets = <Widget>[];
    for (var i = 0; i < timeline.length; i++) {
      final entry = timeline[i];
      switch (entry.type) {
        case ParsedReasoningEntryType.reply:
          if (entry.text != null && entry.text!.trim().isNotEmpty) {
            widgets.add(
              answer?.call(entry.text!) ??
                  StyledMarkdown(
                    data: entry.text!,
                    allowRemoteImages: false,
                    fontSize: fontSize,
                  ),
            );
          }
          break;
        case ParsedReasoningEntryType.tool:
          if (entry.toolStep case final step?) {
            if (step.name == VisualizationTool.id) {
              if (visualization != null) widgets.add(visualization(step));
              break;
            }
            final group = [step];
            if (collapsibleTool(step)) {
              while (i + 1 < timeline.length) {
                final next = timeline[i + 1].toolStep;
                if (next == null || !collapsibleTool(next)) break;
                group.add(next);
                i++;
              }
            }
            widgets.add(group.length > 1
                ? ToolCallGroup(steps: group, buildTile: _buildToolTile)
                : _buildToolTile(step));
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
    if (step.name == LoadReadingSkill.id && step.status == 'success') {
      try {
        final raw = jsonDecode(step.input ?? '');
        if (raw case {'skill': String skill}) {
          return Row(children: [
            Icon(Icons.auto_stories_outlined,
                size: 16, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 6),
            Flexible(
                child: Text(
                    '${L10n.of(context).aiSkills} · ${CompanionCatalog.skillLabel(skill, L10n.of(context))}',
                    style: Theme.of(context).textTheme.labelMedium))
          ]);
        }
      } on FormatException {
        /* A partial event still has the standard status tile. */
      }
    }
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
      return StyledMarkdown(
          data: text, fontSize: _fontSize, allowRemoteImages: false);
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

  Widget _content() => StyledMarkdown(
      data: widget.text, fontSize: widget.fontSize, allowRemoteImages: false);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_isExpanded)
          _content()
        else
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: widget.fontSize * 10),
            child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: _content()),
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
