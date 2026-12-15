import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/book_player/reference_position.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/theme.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/models/ai_quick_prompt_chip.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/ai/quick_prompt_chips.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/ui/status_bar.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:anx_reader/widgets/reading_page/notes_widget.dart';
import 'package:anx_reader/models/reading_time.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:anx_reader/widgets/reading_page/translation_button.dart';
import 'package:anx_reader/widgets/reading_page/tts_widget.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:anx_reader/widgets/common/axis_flex.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
// import 'package:flutter/foundation.dart'
// show debugPrint, defaultTargetPlatform, TargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class ReadingPage extends ConsumerStatefulWidget {
  const ReadingPage({
    super.key,
    required this.book,
    this.cfi,
    required this.initialThemes,
    this.heroTag,
  });

  final Book book;
  final String? cfi;
  final List<ReadTheme> initialThemes;
  final String? heroTag;

  @override
  ConsumerState<ReadingPage> createState() => ReadingPageState();
}

final GlobalKey<ReadingPageState> readingPageKey =
    GlobalKey<ReadingPageState>();
final epubPlayerKey = GlobalKey<EpubPlayerState>();

class ReadingPageState extends ConsumerState<ReadingPage>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  Book? _reference;
  var _referenceKey = GlobalKey<EpubPlayerState>();
  bool _usingReference = false;
  bool _promoting = false;

  EpubPlayerState? get _activePane =>
      _usingReference ? _referenceKey.currentState : epubPlayerKey.currentState;

  void mirrorMark(EpubPlayerState source, String command) {
    if (_reference?.id != _book.id) return;
    final other = source.widget.reference
        ? epubPlayerKey.currentState
        : _referenceKey.currentState;
    if (other != null && other.ready && source.book.id == other.book.id) {
      other.webViewController.execute(command);
    }
  }

  void _activatePane(bool reference) {
    if (_usingReference == reference) return;
    final previous = _activePane;
    if (previous != null && previous.hasSelection) {
      previous.removeOverlay();
      previous.webViewController.execute('clearSelection()');
    }
    _usingReference = reference;
    requestReaderFocus();
  }

  Future<void> _compare() async {
    hideBottomBar();
    final selected = await chooseReference(context, _book);
    if (!mounted || selected == null || _reference?.id == selected.id) return;
    if (!await File(selected.fileFullPath).exists()) {
      if (mounted) AnxToast.show(L10n.of(context).readerReferenceMissing);
      return;
    }
    if (!mounted) return;
    final same = selected.id == _book.id;
    final initial = ReferencePosition.read(selected) ??
        (same ? epubPlayerKey.currentState?.cfi : null);
    _activatePane(true);
    setState(() {
      _aiChat = null;
      _referenceKey = GlobalKey<EpubPlayerState>();
      _reference = selected.copyWith(lastReadPosition: initial);
    });
  }

  void _endCompare() {
    _activatePane(false);
    setState(() => _reference = null);
  }

  Future<void> _continueHere() async {
    final pane = _referenceKey.currentState;
    if (pane == null || !pane.ready || pane.cfi.isEmpty || _promoting) return;
    final at = pane.cfi;
    if (pane.book.id == _book.id && widget.cfi == null) {
      _endCompare();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) epubPlayerKey.currentState?.goToCfi(at);
      });
      return;
    }
    _promoting = true;
    try {
      final current = await bookDao.selectBookById(pane.book.id);
      if (!mounted || !pane.mounted) return;
      if (current.isDeleted ||
          current.filePath != pane.book.filePath ||
          current.md5 != pane.book.md5 ||
          !File(current.fileFullPath).existsSync()) {
        AnxToast.show(L10n.of(context).readerReferenceMissing);
        return;
      }
      Navigator.pop(
          context,
          current.copyWith(
              lastReadPosition: at, readingPercentage: pane.percentage));
    } catch (_) {
      if (mounted) AnxToast.show(L10n.of(context).readerReferenceMissing);
    } finally {
      _promoting = false;
    }
  }

  Future<void> _referenceToc() async {
    final pane = _referenceKey.currentState;
    if (pane == null || !pane.ready) return;
    final item =
        await chooseReferenceChapter(context, pane.paneToc, pane.chapterHref);
    if (item != null && pane.mounted) pane.goToHref(item.href);
  }

  Future<void> _referenceSearch() async {
    final pane = _referenceKey.currentState;
    if (pane == null || !pane.ready) return;
    await showBookLookup(context, pane.book, allowQuote: false,
        onOpen: (passage) async {
      if (!pane.mounted) return;
      final found = await pane.showBookPassage(passage);
      if (!found && mounted) {
        AnxToast.show(L10n.of(context).bookPassageUnavailable);
      }
    });
  }

  Widget _panes(Widget primary) {
    final reference = _reference;
    final pane = _referenceKey.currentState;
    final ready = pane?.ready == true;
    return ReadingPanes(
      primary: primary,
      onPrimary: () => _activatePane(false),
      onReference: () => _activatePane(true),
      reference: reference == null
          ? null
          : EpubPlayer(
              key: _referenceKey,
              book: reference,
              reference: true,
              cfi: reference.lastReadPosition,
              initialThemes: widget.initialThemes,
              onReferenceMoved: (at) => ReferencePosition.save(reference, at),
              showOrHideAppBarAndBottomBar: (bool show) {
                if (show) _referenceToc();
              },
              onLoadEnd: updateState,
              updateParent: updateState,
            ),
      toolbar: reference == null
          ? null
          : ReferenceToolbar(
              title: reference.id == _book.id &&
                      (pane?.chapterTitle.isNotEmpty ?? false)
                  ? pane!.chapterTitle
                  : reference.title,
              onToc: ready && pane!.paneToc.isNotEmpty ? _referenceToc : null,
              onSearch: ready && BookIndex.supports(reference)
                  ? _referenceSearch
                  : null,
              onContinue: ready && pane!.cfi.isNotEmpty ? _continueHere : null,
              onClose: _endCompare,
              onChange: _compare,
            ),
    );
  }

  static const empty = SizedBox.shrink();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late Book _book;
  late Widget _currentPage = empty;
  final Stopwatch _readTimeWatch = Stopwatch();
  DateTime? _sessionStart;
  Timer? _awakeTimer;
  bool bottomBarOffstage = true;
  late String heroTag;
  Widget? _aiChat;
  final aiChatKey = GlobalKey<AiChatStreamState>();
  static const double _aiChatMinWidth = 240;
  late double _aiChatWidth;
  static const double _aiChatMinHeight = 200;
  late double _aiChatHeight;
  bool _isResizingAiChat = false;
  bool bookmarkExists = false;
  bool _progressDetails = false;

  late final FocusNode _readerFocusNode;
  // late final VolumeKeyBoard _volumeKeyBoard;
  // bool _volumeKeyListenerAttached = false;

  @override
  void initState() {
    _readerFocusNode = FocusNode(debugLabel: 'reading_page_focus');
    HardwareKeyboard.instance.addHandler(_globalReaderKeyHandler);

    // Initialize AI panel sizes from persistent storage
    _aiChatWidth = Prefs().aiPanelWidth;
    _aiChatHeight = Prefs().aiPanelHeight;

    if (widget.book.isDeleted) {
      Navigator.pop(context);
      AnxToast.show(L10n.of(context).bookDeleted);
      return;
    }
    if (Prefs().hideStatusBar) {
      hideStatusBar();
    }

    WidgetsBinding.instance.addObserver(this);
    _readTimeWatch.start();
    _sessionStart = DateTime.now();
    setAwakeTimer(Prefs().awakeTime);

    _book = widget.book;
    heroTag = widget.heroTag ?? 'preventHeroWhenStart';
    // _volumeKeyBoard = VolumeKeyBoard.instance;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        requestReaderFocus();
        _maybeShowSyncedProgressNotice();
      }
    });
    // delay 1000ms to prevent hero animation
    if (widget.heroTag == null) {
      Future.delayed(const Duration(milliseconds: 2000), () {
        if (mounted) {
          setState(() {
            heroTag = _book.coverFullPath;
          });
        }
      });
    }
    super.initState();
  }

  Future<void> _maybeShowSyncedProgressNotice() async {
    try {
      final notice = await Sync().takeProgressNoticeForBook(_book);
      if (!mounted || notice == null) return;
      final syncedPct = (notice.syncedPercentage * 100).toStringAsFixed(1);
      final prevPct = (notice.previousPercentage * 100).toStringAsFixed(1);
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 7),
          behavior: SnackBarBehavior.floating,
          content: Text(
            L10n.of(context).syncProgressUpdatedBanner(
              notice.sourceDeviceName,
              '$syncedPct%',
            ),
          ),
          action: SnackBarAction(
            label: L10n.of(context).syncProgressRevertAction('$prevPct%'),
            onPressed: () {
              epubPlayerKey.currentState?.goToCfi(notice.previousPosition);
            },
          ),
        ),
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    _readTimeWatch.stop();
    final elapsedSeconds = _readTimeWatch.elapsed.inSeconds;
    final startedAt = _sessionStart;
    final bookId = _book.id;
    _sessionStart = null;
    _awakeTimer?.cancel();
    WakelockPlus.disable();
    showStatusBar();
    WidgetsBinding.instance.removeObserver(this);
    audioHandler.stop();
    HardwareKeyboard.instance.removeHandler(_globalReaderKeyHandler);
    _readerFocusNode.dispose();

    // Persist reading time BEFORE triggering WebDAV sync so the newly recorded
    // duration is included in the sync snapshot instead of dirtying the DB right
    // after upload.
    readingTimeDao
        .insertReadingTime(
          ReadingTime(
            bookId: bookId,
            readingTime: elapsedSeconds,
          ),
          startedAt: startedAt,
        )
        .catchError((_) {})
        .whenComplete(() {
      Sync().syncData(SyncDirection.upload, null, trigger: SyncTrigger.auto);
    });
    super.dispose();
  }

  void requestReaderFocus() {
    if (!bottomBarOffstage) return;
    // Always re-claim focus after overlays (selection menu / note field).
    _readerFocusNode.requestFocus();
  }

  /// Public entry for overlays (note field, search) that need the keyboard.
  void releaseReaderFocusForChrome() => _releaseReaderFocus();

  void _releaseReaderFocus() {
    if (_readerFocusNode.hasFocus) {
      _readerFocusNode.unfocus();
    }
    // Linux CEF keeps an internal "browser focused" flag and will eat keys
    // (TOC search, Write Idea, etc.). Blur the document and clear CEF focus.
    if (AnxPlatform.isLinux) {
      final c = epubPlayerKey.currentState?.webViewController;
      c?.execute(
        "try { document.activeElement && document.activeElement.blur(); } catch (_) {}",
      );
      c?.setBrowserFocus(false);
    }
  }

  // Future<void> _attachVolumeKeyListener() async {
  //   if (defaultTargetPlatform != TargetPlatform.iOS ||
  //       _volumeKeyListenerAttached) {
  //     return;
  //   }

  //   try {
  //     await _volumeKeyBoard.addListener(_handleVolumeKeyEvent);
  //     _volumeKeyListenerAttached = true;
  //   } catch (error) {
  //     debugPrint('Failed to attach volume key listener: $error');
  //   }
  // }

  // void _handleVolumeKeyEvent(VolumeKey key) {
  //   if (!Prefs().volumeKeyTurnPage || !_readerFocusNode.hasFocus) {
  //     return;
  //   }

  //   if (key == VolumeKey.up) {
  //     epubPlayerKey.currentState?.prevPage();
  //   } else if (key == VolumeKey.down) {
  //     epubPlayerKey.currentState?.nextPage();
  //   }
  // }

  bool _isEditingText() {
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  /// CEF steals GTK focus after clicks into the reader, so Flutter [Focus]
  /// page-turn shortcuts stop after the first key. Handle them globally while
  /// chrome is hidden, but never when a text field is focused (search, etc.).
  bool _globalReaderKeyHandler(KeyEvent event) {
    // Only needed on Linux CEF; other desktops keep focus on the Flutter view.
    if (!AnxPlatform.isLinux) return false;
    if (!mounted || !bottomBarOffstage) return false;
    if (_isEditingText()) return false;
    // When Flutter still has focus, the Focus widget handles keys.
    if (_readerFocusNode.hasFocus) return false;
    if (event is! KeyDownEvent) return false;
    final result =
        _handleReaderKeyEvent(_readerFocusNode, event, requireFocus: false);
    return result == KeyEventResult.handled;
  }

  KeyEventResult _handleReaderKeyEvent(FocusNode node, KeyEvent event,
      {bool requireFocus = true}) {
    if (ModalRoute.of(context)?.isCurrent != true)
      return KeyEventResult.ignored;
    if (requireFocus && !_readerFocusNode.hasFocus) {
      return KeyEventResult.ignored;
    }

    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }

    final logicalKey = event.logicalKey;

    if (logicalKey == LogicalKeyboardKey.arrowRight ||
        logicalKey == LogicalKeyboardKey.arrowDown ||
        logicalKey == LogicalKeyboardKey.pageDown ||
        logicalKey == LogicalKeyboardKey.space) {
      // Clear any active text selection so keys turn pages instead of panning (#966).
      _activePane?.nextPage();
      return KeyEventResult.handled;
    }

    if (logicalKey == LogicalKeyboardKey.arrowLeft ||
        logicalKey == LogicalKeyboardKey.arrowUp ||
        logicalKey == LogicalKeyboardKey.pageUp) {
      _activePane?.prevPage();
      return KeyEventResult.handled;
    }

    if (logicalKey == LogicalKeyboardKey.enter) {
      showOrHideAppBarAndBottomBar(true);
      return KeyEventResult.handled;
    }

    // Handle Ctrl+[ and Ctrl+] for page turning when keyboard shortcut is enabled
    if (Prefs().keyboardShortcutTurnPage) {
      final isControlPressed = HardwareKeyboard.instance.isControlPressed;
      if (isControlPressed && logicalKey == LogicalKeyboardKey.bracketLeft) {
        _activePane?.prevPage();
        return KeyEventResult.handled;
      }
      if (isControlPressed && logicalKey == LogicalKeyboardKey.bracketRight) {
        _activePane?.nextPage();
        return KeyEventResult.handled;
      }
      final bool isSimulatedCtrlLeft = event.character == '\u001b';
      final bool isSimulatedCtrlRight = event.character == '\u001d';
      if (isSimulatedCtrlLeft) {
        _activePane?.prevPage();
        return KeyEventResult.handled;
      }
      if (isSimulatedCtrlRight) {
        _activePane?.nextPage();
        return KeyEventResult.handled;
      }
    }

    if (Prefs().volumeKeyTurnPage) {
      if (event.physicalKey == PhysicalKeyboardKey.audioVolumeUp) {
        _activePane?.prevPage();
        return KeyEventResult.handled;
      }
      if (event.physicalKey == PhysicalKeyboardKey.audioVolumeDown) {
        _activePane?.nextPage();
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.resumed:
        if (!_readTimeWatch.isRunning) {
          _readTimeWatch.start();
        }
        _sessionStart ??= DateTime.now();
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        if (_readTimeWatch.isRunning) {
          _readTimeWatch.stop();
        }
        if (state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.detached) {
          final elapsedSeconds = _readTimeWatch.elapsed.inSeconds;
          if (elapsedSeconds > 5) {
            epubPlayerKey.currentState?.saveReadingProgress();
            readingTimeDao.insertReadingTime(
              ReadingTime(
                bookId: _book.id,
                readingTime: elapsedSeconds,
              ),
              startedAt: _sessionStart,
            );
          }
          _readTimeWatch.reset();
          _sessionStart = null;
        }
        break;
    }
  }

  Future<void> setAwakeTimer(int minutes) async {
    _awakeTimer?.cancel();
    _awakeTimer = null;
    WakelockPlus.enable();
    _awakeTimer = Timer.periodic(Duration(minutes: minutes), (timer) {
      WakelockPlus.disable();
      _awakeTimer?.cancel();
      _awakeTimer = null;
    });
  }

  void resetAwakeTimer() {
    setAwakeTimer(Prefs().awakeTime);
  }

  void showBottomBar() {
    setState(() {
      showStatusBarWithoutResize();
      bottomBarOffstage = false;
      _releaseReaderFocus();
    });
  }

  void hideBottomBar() {
    setState(() {
      _currentPage = empty;
      _progressDetails = false;
      bottomBarOffstage = true;
      if (Prefs().hideStatusBar) {
        hideStatusBar();
      }
      requestReaderFocus();
    });
  }

  void showOrHideAppBarAndBottomBar(bool show) {
    if (show) {
      showBottomBar();
    } else {
      hideBottomBar();
    }
  }

  Future<void> tocHandler() async {
    hideBottomBar();
    _scaffoldKey.currentState?.openDrawer();
  }

  void noteHandler() {
    setState(() {
      _currentPage = ReadingNotes(book: _book);
    });
  }

  void progressHandler() {
    setState(() {
      _progressDetails = !identical(_currentPage, empty) || !_progressDetails;
      _currentPage = empty;
    });
  }

  Future<void> styleHandler(StateSetter modalSetState) async {
    List<ReadTheme> themes = await themeDao.selectThemes();
    setState(() {
      _currentPage = StyleWidget(
        themes: themes,
        epubPlayerKey: epubPlayerKey,
        setCurrentPage: (Widget page) {
          modalSetState(() {
            _currentPage = page;
          });
        },
        hideAppBarAndBottomBar: showOrHideAppBarAndBottomBar,
      );
    });
  }

  Future<void> ttsHandler() async {
    setState(() {
      _currentPage = TtsWidget(
        epubPlayerKey: epubPlayerKey,
      );
    });
  }

  double _aiChatMaxWidth(BuildContext context) {
    final totalWidth = MediaQuery.of(context).size.width;
    final maxByPercentage = totalWidth * 0.65;
    final maxByRemaining = totalWidth - 320;
    final maxWidth = math.min(maxByPercentage, maxByRemaining);
    return math.max(_aiChatMinWidth, maxWidth);
  }

  double _aiChatMaxHeight(BuildContext context) {
    final totalHeight = MediaQuery.of(context).size.height;
    final maxByPercentage = totalHeight * 0.60;
    final maxByRemaining = totalHeight - 320;
    final maxHeight = math.min(maxByPercentage, maxByRemaining);
    return math.max(_aiChatMinHeight, maxHeight);
  }

  void _beginAiChatResize(double globalDx) {
    setState(() {
      _isResizingAiChat = true;
    });
  }

  void _applyAiChatResizeDelta(double delta, BuildContext context) {
    final maxWidth = _aiChatMaxWidth(context);
    final updated =
        (_aiChatWidth - delta).clamp(_aiChatMinWidth, maxWidth).toDouble();
    if (updated != _aiChatWidth) {
      setState(() {
        _aiChatWidth = updated;
      });
    }
  }

  void _endAiChatResize() {
    if (_isResizingAiChat) {
      setState(() {
        _isResizingAiChat = false;
      });
      // Save the panel sizes to persistent storage
      Prefs().aiPanelWidth = _aiChatWidth;
      Prefs().aiPanelHeight = _aiChatHeight;
    }
  }

  void _beginAiChatResizeVertical(double globalDy) {
    setState(() {
      _isResizingAiChat = true;
    });
  }

  void _applyAiChatResizeDeltaVertical(double delta, BuildContext context) {
    final maxHeight = _aiChatMaxHeight(context);
    final updated =
        (_aiChatHeight - delta).clamp(_aiChatMinHeight, maxHeight).toDouble();
    if (updated != _aiChatHeight) {
      setState(() {
        _aiChatHeight = updated;
      });
    }
  }

  Future<void> onLoadEnd() async {
    if (EnvVar.enableAIFeature && BookIndex.supports(_book)) {
      unawaited(BookIndex.instance.warmUp(_book));
    }
  }

  List<Widget> _buildAiChatTrailing(BuildContext context) {
    return [
      IconButton(
        onPressed: () {
          setState(() {
            Prefs().aiPanelPosition =
                Prefs().aiPanelPosition == AiPanelPositionEnum.right
                    ? AiPanelPositionEnum.bottom
                    : AiPanelPositionEnum.right;
            // Rebuild the _aiChat widget to update the button
            _rebuildAiChat();
          });
        },
        icon: Icon(
          Prefs().aiPanelPosition == AiPanelPositionEnum.right
              ? Icons.arrow_downward
              : Icons.arrow_forward,
        ),
        tooltip: Prefs().aiPanelPosition == AiPanelPositionEnum.right
            ? L10n.of(context).aiShowAtBottom
            : L10n.of(context).aiShowAtRight,
      ),
      IconButton(
        onPressed: () {
          setState(() {
            _aiChat = null;
          });
        },
        icon: const Icon(Icons.close),
      ),
    ];
  }

  void _rebuildAiChat() {
    if (_aiChat == null) return;
    final maxWidth = _aiChatMaxWidth(context);
    final maxHeight = _aiChatMaxHeight(context);
    _aiChatWidth = _aiChatWidth.clamp(_aiChatMinWidth, maxWidth);
    _aiChatHeight = _aiChatHeight.clamp(_aiChatMinHeight, maxHeight);
    _aiChat = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: AiChatStream(
            bookId: _book.id,
            bookTitle: _book.title,
            key: aiChatKey,
            readerBook: _book,
            onOpenPassage: (passage) {
              setState(() => _aiChat = null);
              _openBookSource(passage);
            },
            initialMessage: null,
            sendImmediate: false,
            quickPromptChips: _getAiQuickPromptChips(),
            trailing: _buildAiChatTrailing(context),
          ),
        ),
      ],
    );
  }

  List<AiQuickPromptChip> _getAiQuickPromptChips() {
    return buildDefaultAiQuickPromptChips(context, inReader: true);
  }

  void _openReadingGuide() {
    final chat = aiChatKey.currentState;
    if (chat != null) {
      chat.insertReadingGuide();
      return;
    }
    showAiChat(content: L10n.of(context).aiReadingGuidePrompt);
  }

  Future<void> showAiChat({
    String? content,
    AiReadingQuoteContext? quoteContext,
    bool sendImmediate = false,
  }) async {
    List<AiQuickPromptChip> quickPrompts = _getAiQuickPromptChips();

    // Determine display mode
    final displayMode = Prefs().aiChatDisplayMode;
    final screenWidth = MediaQuery.of(navigatorKey.currentContext!).size.width;

    bool shouldShowAsPopup = false;

    switch (displayMode) {
      case AiChatDisplayMode.adaptive:
        // Show as popup if width < 600
        shouldShowAsPopup = screenWidth < 600;
        break;
      case AiChatDisplayMode.popup:
        // Always show as popup
        shouldShowAsPopup = true;
        break;
      case AiChatDisplayMode.split:
        // Always show as split screen
        shouldShowAsPopup = false;
        break;
    }

    if (shouldShowAsPopup || _reference != null) {
      showModalBottomSheet(
          context: navigatorKey.currentContext!,
          isScrollControlled: true,
          showDragHandle: false,
          useSafeArea: true,
          enableDrag: false,
          clipBehavior: Clip.hardEdge,
          builder: (context) => PointerInterceptor(
                child: ReaderPanel(
                  initial: .62,
                  avoidKeyboard: false, // AiChatStream has its own Scaffold.
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: AiChatStream(
                      bookId: _book.id,
                      bookTitle: _book.title,
                      key: aiChatKey,
                      readerBook: _book,
                      onOpenPassage: (passage) {
                        Navigator.pop(context);
                        _openBookSource(passage);
                      },
                      initialMessage: content,
                      initialQuoteContext: quoteContext,
                      sendImmediate: sendImmediate,
                      quickPromptChips: quickPrompts,
                    ),
                  ),
                ),
              ));
    } else {
      setState(() {
        final maxWidth = _aiChatMaxWidth(navigatorKey.currentContext!);
        final maxHeight = _aiChatMaxHeight(navigatorKey.currentContext!);
        _aiChatWidth = _aiChatWidth.clamp(_aiChatMinWidth, maxWidth);
        _aiChatHeight = _aiChatHeight.clamp(_aiChatMinHeight, maxHeight);
        _aiChat = Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: AiChatStream(
                bookId: _book.id,
                bookTitle: _book.title,
                key: aiChatKey,
                readerBook: _book,
                onOpenPassage: (passage) {
                  setState(() => _aiChat = null);
                  _openBookSource(passage);
                },
                initialMessage: content,
                initialQuoteContext: quoteContext,
                sendImmediate: sendImmediate,
                quickPromptChips: quickPrompts,
                trailing: _buildAiChatTrailing(navigatorKey.currentContext!),
              ),
            ),
          ],
        );
      });
      if (quoteContext != null && !quoteContext.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          aiChatKey.currentState?.setQuoteContext(quoteContext);
        });
      }
    }
  }

  Future<void> findInBook() async {
    final quote = await showBookLookup(context, _book, onOpen: _openBookSource);
    if (mounted && quote != null) await showAiChat(quoteContext: quote);
  }

  Future<void> _openBookSource(BookPassage passage) async {
    hideBottomBar();
    final found = await epubPlayerKey.currentState?.showBookPassage(passage);
    if (mounted && found != true) {
      AnxToast.show(L10n.of(context).bookPassageUnavailable);
    }
  }

  void updateState() {
    if (mounted) {
      setState(() {
        bookmarkExists = epubPlayerKey.currentState?.bookmarkExists ?? false;
      });
    }
  }

  void _toggleChat() {
    // Determine if should show as split based on display mode
    final displayMode = Prefs().aiChatDisplayMode;
    final screenWidth = MediaQuery.of(context).size.width;

    bool shouldShowAsSplit = false;
    switch (displayMode) {
      case AiChatDisplayMode.adaptive:
        shouldShowAsSplit = screenWidth >= 600;
        break;
      case AiChatDisplayMode.split:
        shouldShowAsSplit = true;
        break;
      case AiChatDisplayMode.popup:
        shouldShowAsSplit = false;
        break;
    }

    if (shouldShowAsSplit && _aiChat != null) {
      setState(() {
        _aiChat = null;
      });
      return;
    }

    showOrHideAppBarAndBottomBar(false);
    showAiChat();
  }

  Future<void> _copyChapter() async {
    final l = L10n.of(context);
    try {
      var content = await epubPlayerKey.currentState?.theChapterContent();
      var len = content?.length ?? 0;
      if (len > 0) {
        await Clipboard.setData(ClipboardData(text: content!));
      }
      AnxToast.show(l.readingPageCopiedCharacters(len));
    } catch (e) {
      AnxToast.show(l.readingPageErrorCopyingContent);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final player = epubPlayerKey.currentState;
    final canFind = BookIndex.supports(_book);
    final size = MediaQuery.sizeOf(context);
    final compact = size.width < 365;
    final bottomTranslation = size.width < 600 && size.height >= 440;
    final bookmarkIcon =
        Icon(bookmarkExists ? Icons.bookmark : Icons.bookmark_border);
    void bookmark() {
      if (player == null) return;
      if (bookmarkExists) {
        player.removeAnnotation(player.bookmarkCfi);
      } else {
        player.addBookmarkHere();
      }
    }

    Widget tool(IconData icon, String label, VoidCallback action) => Expanded(
          child: TextButton(
            onPressed: action,
            style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 6)),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 22),
              const SizedBox(height: 3),
              Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall),
            ]),
          ),
        );
    Offstage controller = Offstage(
      offstage: bottomBarOffstage,
      child: PointerInterceptor(
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                  onTap: () {
                    showOrHideAppBarAndBottomBar(false);
                  },
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (details) {},
                  onVerticalDragEnd: (details) {},
                  child: Container(
                    color: Colors.black.withAlpha(30),
                  )),
            ),
            Column(
              children: [
                AppBar(
                  title: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_book.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      if (player != null &&
                          (player.translation.active ||
                              player.translation.canContinue))
                        Text(
                          player.translation.running
                              ? ReaderTranslationButton.label(
                                  l, player.translation)
                              : l.readerTranslateContinue,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(
                                color: Theme.of(context).colorScheme.primary,
                              ),
                        ),
                    ],
                  ),
                  leading: IconButton(
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () {
                      // close reading page
                      Navigator.pop(context);
                    },
                  ),
                  titleSpacing: 4,
                  actions: [
                    if (player != null && !bottomTranslation)
                      ReaderTranslationButton(
                          book: _book,
                          session: player.translation,
                          onChanged: player.applyTranslation),
                    if (canFind && !compact)
                      IconButton(
                          tooltip: l.readerFind,
                          icon: const Icon(Icons.search),
                          onPressed: findInBook),
                    if (EnvVar.enableAIFeature)
                      IconButton(
                          tooltip: l.aiChat,
                          icon: const Icon(Icons.auto_awesome_outlined),
                          onPressed: _toggleChat),
                    if (!compact)
                      IconButton(
                          tooltip: l.readingPageBookmark,
                          icon: bookmarkIcon,
                          onPressed: bookmark),
                    PopupMenuButton<String>(
                      tooltip: l.more,
                      icon: const Icon(EvaIcons.more_vertical),
                      onSelected: (action) {
                        switch (action) {
                          case 'find':
                            findInBook();
                          case 'compare':
                            _compare();
                          case 'focus':
                            hideBottomBar();
                            player?.toggleReadingFocus();
                          case 'copy':
                            _copyChapter();
                          case 'bookmark':
                            bookmark();
                          case 'details':
                            Navigator.push(
                                context,
                                CupertinoPageRoute(
                                    builder: (_) =>
                                        BookDetail(book: widget.book)));
                        }
                      },
                      itemBuilder: (_) => [
                        if (canFind && compact)
                          PopupMenuItem(
                              value: 'find',
                              child: ListTile(
                                  leading: const Icon(Icons.search),
                                  title: Text(l.readerFind))),
                        if (compact)
                          PopupMenuItem(
                              value: 'bookmark',
                              child: ListTile(
                                  leading: bookmarkIcon,
                                  title: Text(l.readingPageBookmark))),
                        if (_book.filePath.toLowerCase().endsWith('.epub')) ...[
                          PopupMenuItem(
                              value: 'compare',
                              child: ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  leading:
                                      const Icon(Icons.view_agenda_outlined),
                                  title: Text(l.readerCompare))),
                          PopupMenuItem(
                              value: 'focus',
                              child: ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  leading: const Icon(
                                      Icons.center_focus_strong_outlined),
                                  title: Text(player?.focusedReading == true
                                      ? l.readerStopFocus
                                      : l.readerFocus))),
                        ],
                        PopupMenuItem(
                            value: 'copy',
                            child: Text(l.readingPageCopyChapterContent)),
                        PopupMenuItem(
                            value: 'details',
                            child: Text(l.readingPageBookDetails)),
                      ],
                    ),
                  ],
                ),
                const Spacer(),
                BottomSheet(
                  onClosing: () {},
                  enableDrag: false,
                  builder: (context) => SafeArea(
                    top: false,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 600),
                      child: StatefulBuilder(
                        builder: (BuildContext context, StateSetter setState) {
                          final hasContent = !identical(_currentPage, empty);
                          return IntrinsicHeight(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (hasContent)
                                  Expanded(
                                    child: _currentPage,
                                  ),
                                if (!hasContent &&
                                    player != null &&
                                    !bottomBarOffstage)
                                  ReaderProgressBar(
                                    pages: _progressDetails
                                        ? (
                                            player.chapterCurrentPage,
                                            player.chapterTotalPages
                                          )
                                        : null,
                                    chapter: player.chapterTitle,
                                    progress: player.percentage,
                                    onPrevious: player.prevChapter,
                                    onNext: player.nextChapter,
                                    onSeek: player.goToPercentage,
                                  ),
                                if (bottomTranslation &&
                                    !hasContent &&
                                    player != null &&
                                    !bottomBarOffstage)
                                  ReaderTranslationButton(
                                    quickRow: true,
                                    book: _book,
                                    session: player.translation,
                                    onChanged: player.applyTranslation,
                                  ),
                                Row(children: [
                                  tool(
                                      Icons.toc, l.readingContents, tocHandler),
                                  tool(EvaIcons.edit, l.navBarNotes,
                                      noteHandler),
                                  tool(Icons.data_usage, l.readerProgress,
                                      progressHandler),
                                  tool(Icons.color_lens, l.readingPageStyle,
                                      () => styleHandler(setState)),
                                  tool(EvaIcons.headphones,
                                      l.contextMenuNarrate, ttsHandler),
                                ]),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: Hero(
        tag: widget.heroTag ??
            (Prefs().openBookAnimation ? _book.coverFullPath : heroTag),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: SizedBox(
            height: MediaQuery.of(context).size.height,
            width: MediaQuery.of(context).size.width,
            child: Scaffold(
              key: _scaffoldKey,
              resizeToAvoidBottomInset: false,
              drawer: PointerInterceptor(
                child: Drawer(
                  width: math.min(
                    MediaQuery.of(context).size.width * 0.8,
                    420,
                  ),
                  child: SafeArea(
                    child: TocWidget(
                      epubPlayerKey: epubPlayerKey,
                      onReadingGuide:
                          EnvVar.enableAIFeature ? _openReadingGuide : null,
                      hideAppBarAndBottomBar: showOrHideAppBarAndBottomBar,
                      closeDrawer: () {
                        _scaffoldKey.currentState?.closeDrawer();
                      },
                    ),
                  ),
                ),
              ),
              body: Stack(
                children: [
                  AxisFlex(
                    axis: Prefs().aiPanelPosition == AiPanelPositionEnum.right
                        ? Axis.horizontal
                        : Axis.vertical,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: MouseRegion(
                          onHover: (PointerHoverEvent detail) {
                            if (!Prefs().showMenuOnHover) return;
                            var y = detail.position.dy;
                            if (y < 30 ||
                                y > MediaQuery.of(context).size.height - 30) {
                              showOrHideAppBarAndBottomBar(true);
                            }
                          },
                          child: Focus(
                            focusNode: _readerFocusNode,
                            onKeyEvent: _handleReaderKeyEvent,
                            child: Stack(
                              children: [
                                Positioned.fill(
                                    child: _panes(EpubPlayer(
                                  key: epubPlayerKey,
                                  book: _book,
                                  cfi: widget.cfi,
                                  showOrHideAppBarAndBottomBar:
                                      showOrHideAppBarAndBottomBar,
                                  onLoadEnd: onLoadEnd,
                                  initialThemes: widget.initialThemes,
                                  updateParent: updateState,
                                ))),
                                if (_isResizingAiChat)
                                  SizedBox.expand(
                                    child: Container(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .surface
                                          .withAlpha(1),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (_aiChat != null)
                        GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onHorizontalDragStart: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.right
                              ? (details) {
                                  _beginAiChatResize(details.globalPosition.dx);
                                }
                              : null,
                          onHorizontalDragUpdate: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.right
                              ? (details) {
                                  _applyAiChatResizeDelta(
                                    details.delta.dx,
                                    context,
                                  );
                                }
                              : null,
                          onHorizontalDragEnd: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.right
                              ? (_) {
                                  _endAiChatResize();
                                }
                              : null,
                          onHorizontalDragCancel: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.right
                              ? () {
                                  _endAiChatResize();
                                }
                              : null,
                          onVerticalDragStart: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.bottom
                              ? (details) {
                                  _beginAiChatResizeVertical(
                                      details.globalPosition.dy);
                                }
                              : null,
                          onVerticalDragUpdate: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.bottom
                              ? (details) {
                                  _applyAiChatResizeDeltaVertical(
                                    details.delta.dy,
                                    context,
                                  );
                                }
                              : null,
                          onVerticalDragEnd: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.bottom
                              ? (_) {
                                  _endAiChatResize();
                                }
                              : null,
                          onVerticalDragCancel: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.bottom
                              ? () {
                                  _endAiChatResize();
                                }
                              : null,
                          child: MouseRegion(
                            cursor: Prefs().aiPanelPosition ==
                                    AiPanelPositionEnum.right
                                ? SystemMouseCursors.resizeColumn
                                : SystemMouseCursors.resizeRow,
                            child: Prefs().aiPanelPosition ==
                                    AiPanelPositionEnum.right
                                ? VerticalDivider(
                                    width: 2,
                                    thickness: 1,
                                  )
                                : Divider(
                                    height: 2,
                                    thickness: 1,
                                  ),
                          ),
                        ),
                      if (_aiChat != null)
                        SizedBox(
                          key: const ValueKey('ai-chat-panel'),
                          width: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.right
                              ? _aiChatWidth
                              : null,
                          height: Prefs().aiPanelPosition ==
                                  AiPanelPositionEnum.bottom
                              ? _aiChatHeight
                              : null,
                          child: _aiChat,
                        )
                    ],
                  ),
                  controller,
                  // TTS floating action button: always in the tree when toolbar
                  // is hidden; TtsFab handles its own show/hide internally so
                  // its State (expanded flag) is never destroyed mid-session.
                  if (bottomBarOffstage)
                    const Positioned(
                      right: 16,
                      bottom: 24,
                      child: TtsFab(),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
