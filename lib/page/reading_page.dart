import 'package:anx_reader/widgets/reading_page/reader_desktop.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/semantic_index.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/widgets/reading_page/progress_notice.dart';
import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/book_player/reference_position.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/theme.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/reading_session.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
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
import 'package:anx_reader/widgets/reading_page/epub_page_input.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
// import 'package:flutter/foundation.dart'
// show debugPrint, defaultTargetPlatform, TargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class ReadingPage extends ConsumerStatefulWidget {
  const ReadingPage({
    super.key,
    required this.book,
    this.cfi,
    this.resumeAtCfi = false,
    this.targetText,
    required this.initialThemes,
  });

  final Book book;
  final String? cfi;
  final bool resumeAtCfi;
  final String? targetText;
  final List<ReadTheme> initialThemes;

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
    _showReference(selected, initial);
  }

  void refreshReplacements() {
    epubPlayerKey.currentState?.reloadReplacements();
    _referenceKey.currentState?.reloadReplacements();
  }

  void openNoteReference(Book book, String cfi) {
    hideBottomBar();
    final pane = _referenceKey.currentState;
    if (_reference?.id == book.id && pane != null && pane.ready) {
      _focusReference();
      pane.goToCfi(cfi);
      return;
    }
    _showReference(book, cfi);
  }

  void _focusReference() {
    if (_desktop.open) _desktop.openSource(comparing: true);
    _activatePane(true);
  }

  void _focusPrimarySource() {
    if (!_desktop.enabled(context)) return;
    _activatePane(false);
    if (_desktop.open) _desktop.openSource();
  }

  void _showReference(Book selected, String? initial) {
    _focusReference();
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
    final fraction = pane.percentage;
    if (pane.book.id == _book.id && widget.cfi == null) {
      _endCompare();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) epubPlayerKey.currentState?.continueAt(at, fraction);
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
      Navigator.pop<ReaderDestination>(context, (
        book: current.copyWith(
            lastReadPosition: at, readingPercentage: fraction),
        passage: null,
      ));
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
        await chooseReferenceChapter(context, pane.paneToc, pane.chapterHref, guard: _directory);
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
      panelBelow: _aiChat != null &&
          Prefs().aiPanelPosition == AiPanelPositionEnum.bottom,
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

  late final _desktop = ReaderDesktopController(
    changed: () => setState(() {}),
    hideChrome: hideBottomBar,
    focusReader: requestReaderFocus,
    closeChatHistory: () => aiChatKey.currentState?.dismissHistory() ?? false,
  );

  static const empty = SizedBox.shrink();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late final Book _book;
  late final bool _deletedAtOpen;
  late Widget _currentPage = empty;
  final _readingTime = ForegroundReadingTime();
  Timer? _awakeTimer;
  late final _directory = ReaderDrawerGuard(onBlockedChanged: (blocked) {
    if (!mounted) return;
    epubPlayerKey.currentState?.setDrawerOpen(blocked);
    _referenceKey.currentState?.setDrawerOpen(blocked);
  });

  bool get directoryOpen => _directory.blocked;
  bool bottomBarOffstage = true;
  int _panelRevision = 0;
  bool _opened = false;
  bool _awake = false;
  late final _chrome = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 170),
  )..addStatusListener((status) {
      if (status == AnimationStatus.dismissed && mounted && bottomBarOffstage) {
        setState(() {
          _currentPage = empty;
          _progressDetails = false;
        });
      }
    });
  late final _chromeProgress =
      _chrome.drive(CurveTween(curve: Curves.easeInOut));
  late final _split = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  )..addStatusListener((status) {
      if (status == AnimationStatus.dismissed && mounted) {
        setState(() => _aiChat = null);
      }
    });
  late final _splitProgress = _split.drive(CurveTween(curve: Curves.easeInOut));
  bool get _splitOpen =>
      _aiChat != null && _split.status != AnimationStatus.reverse;
  bool get _reduced => MediaQuery.disableAnimationsOf(context);

  void _closeSplit() {
    _endAiChatResize();
    if (_reduced || _split.value == 0) {
      _split.value = 0;
      setState(() => _aiChat = null);
    } else {
      setState(() { _split.reverse(); });
    }
    requestReaderFocus();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_deletedAtOpen || !_reduced) return;
    if (_chrome.isAnimating) _chrome.value = bottomBarOffstage ? 0 : 1;
    if (_split.isAnimating) _split.value = _splitOpen ? 1 : 0;
  }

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
    super.initState();
    _book = widget.book;
    _deletedAtOpen = _book.isDeleted;
    if (_deletedAtOpen) {
      // Wait until the navigator has finished pushing this route. Another
      // route may already have covered it or the caller may have backed out.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final route = ModalRoute.of(context);
        if (route == null || !route.isActive || route.isFirst) return;
        if (route.isCurrent) {
          final message = L10n.of(context).bookDeleted;
          Navigator.of(context).pop();
          if (navigatorKey.currentContext != null &&
              AnxToast.fToast.context?.mounted == true) {
            AnxToast.show(message);
          }
        } else {
          route.navigator?.removeRoute(route);
        }
      });
      return;
    }

    _readerFocusNode = FocusNode(debugLabel: 'reading_page_focus');
    HardwareKeyboard.instance.addHandler(_globalReaderKeyHandler);

    // Initialize AI panel sizes from persistent storage
    _aiChatWidth = Prefs().aiPanelWidth;
    _aiChatHeight = Prefs().aiPanelHeight;

    ReaderSystemBars.enter(this, immersive: Prefs().hideStatusBar);

    WidgetsBinding.instance.addObserver(this);
    _readingTime.start();
    setAwakeTimer(Prefs().awakeTime);

    // _volumeKeyBoard = VolumeKeyBoard.instance;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        requestReaderFocus();
      }
    });
  }

  final _progressNotice = ReaderProgressNotice();

  Future<void> _maybeShowSyncedProgressNotice() async {
    try {
      final notice = await Sync().takeProgressNoticeForBook(_book);
      if (!mounted || notice == null) return;
      _progressNotice.show(
          context, notice, (cfi) => epubPlayerKey.currentState
              ?.continueAt(cfi, notice.previousPercentage));
    } catch (_) {}
  }

  @override
  void dispose() {
    if (_deletedAtOpen) {
      super.dispose();
      return;
    }
    final session = _readingTime.take(finish: true);
    final bookId = _book.id;
    _chrome.dispose();
    _split.dispose();
    _awakeTimer?.cancel();
    if (_awake) WakelockPlus.disable();
    ReaderSystemBars.leave(this);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(TtsHandler().close(this));
    HardwareKeyboard.instance.removeHandler(_globalReaderKeyHandler);
    _readerFocusNode.dispose();

    // Persist reading time BEFORE triggering cloud sync so the newly recorded
    // duration is included in the sync snapshot instead of dirtying the DB right
    // after upload.
    epubPlayerKey.currentState?.saveReadingProgress();
    if (session != null) {
      readingTimeDao
          .insertReadingTime(
            ReadingTime(
              bookId: bookId,
              readingTime: session.seconds,
            ),
            startedAt: session.start,
          )
          .catchError((_) {})
          .whenComplete(() {
        Sync().syncData(SyncDirection.upload, null, trigger: SyncTrigger.auto);
      });
    }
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

  /// CEF steals GTK focus after clicks into the reader, so Flutter [Focus]
  /// page-turn shortcuts stop after the first key. Handle them globally while
  /// chrome is hidden, but never when a text field is focused (search, etc.).
  bool _globalReaderKeyHandler(KeyEvent event) {
    // Only needed on Linux CEF; other desktops keep focus on the Flutter view.
    if (!AnxPlatform.isLinux) return false;
    if (!mounted || !bottomBarOffstage) return false;
    if (readerIsEditingText) return false;
    // When Flutter still has focus, the Focus widget handles keys.
    if (_readerFocusNode.hasFocus) return false;
    if (event is! KeyDownEvent) return false;
    final result =
        _handleReaderKeyEvent(_readerFocusNode, event, requireFocus: false);
    return result == KeyEventResult.handled;
  }

  KeyEventResult _handleReaderKeyEvent(FocusNode node, KeyEvent event,
      {bool requireFocus = true}) {
    if (directoryOpen || ModalRoute.of(context)?.isCurrent != true)
      return KeyEventResult.ignored;
    if (requireFocus && !_readerFocusNode.hasFocus) {
      return KeyEventResult.ignored;
    }

    if (event is! KeyDownEvent || readerIsEditingText) {
      return KeyEventResult.ignored;
    }

    final logicalKey = event.logicalKey;
    // Escape is handled by the innermost menu, then the desktop reader.
    // Ctrl+[ and Escape can both report the same character on Windows.
    if (logicalKey == LogicalKeyboardKey.escape && _desktop.enabled(context)) {
      return KeyEventResult.ignored;
    }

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

    if (_activePane?.pageInput.onShortcut(event) == true) {
      return KeyEventResult.handled;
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
    if (state == AppLifecycleState.resumed) {
      if (_awake) WakelockPlus.enable();
      _readingTime.start();
      return;
    }
    final session = _readingTime.take(finish: true);
    if (state != AppLifecycleState.inactive) {
      epubPlayerKey.currentState?.saveReadingProgress();
    }
    if (session != null) {
      unawaited(readingTimeDao.insertReadingTime(
        ReadingTime(bookId: _book.id, readingTime: session.seconds),
        startedAt: session.start,
      ));
    }
  }

  void setAwakeTimer(int minutes) {
    _awakeTimer?.cancel();
    _awakeTimer = null;
    if (_awake != (minutes > 0)) {
      _awake = minutes > 0;
      WakelockPlus.toggle(enable: _awake);
    }
    if (!_awake) return;
    _awakeTimer = Timer(Duration(minutes: minutes), () {
      _awake = false;
      WakelockPlus.disable();
      _awakeTimer = null;
    });
  }

  void resetAwakeTimer() {
    setAwakeTimer(Prefs().awakeTime);
  }

  void showBottomBar() {
    if (!bottomBarOffstage || !mounted) return;
    setState(() {
      ReaderSystemBars.chrome(this, visible: true);
      bottomBarOffstage = false;
      if (_reduced) {
        _chrome.value = 1;
      } else {
        _chrome.forward();
      }
      _releaseReaderFocus();
    });
  }

  void hideBottomBar() {
    if (bottomBarOffstage || !mounted) return;
    _panelRevision++;
    setState(() {
      bottomBarOffstage = true;
      if (_reduced || _chrome.value == 0) {
        _chrome.value = 0;
        _currentPage = empty;
        _progressDetails = false;
      } else {
        _chrome.reverse();
      }
      if (Prefs().hideStatusBar) {
        ReaderSystemBars.chrome(this, visible: false);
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
    if (_desktop.enabled(context)) {
      _desktop.showDirectory();
      return;
    }
    hideBottomBar();
    if (!_reduced) {
      final scaffold = _scaffoldKey.currentState;
      if (scaffold != null) _directory.open(scaffold.openDrawer);
      return;
    }
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: Duration.zero,
      pageBuilder: (context, _, __) => Align(
        alignment: AlignmentDirectional.centerStart,
        child: _directory.surface(_drawer(() => Navigator.pop(context)), modal: true),
      ),
    );
  }

  void noteHandler() {
    if (_desktop.enabled(context)) {
      _desktop.showNotes();
      return;
    }
    _panelRevision++;
    setState(() {
      _currentPage = ReadingNotes(book: _book);
    });
  }

  void progressHandler() {
    _panelRevision++;
    setState(() {
      _progressDetails = !identical(_currentPage, empty) || !_progressDetails;
      _currentPage = empty;
    });
  }

  Future<void> styleHandler() async {
    final revision = ++_panelRevision;
    final themes = await themeDao.selectThemes();
    if (!mounted || bottomBarOffstage || revision != _panelRevision) return;
    setState(() {
      _currentPage = StyleWidget(
        themes: themes,
        epubPlayerKey: epubPlayerKey,
        setCurrentPage: (Widget page) {
          if (!mounted || revision != _panelRevision) return;
          setState(() {
            _currentPage = page;
          });
        },
        hideAppBarAndBottomBar: showOrHideAppBarAndBottomBar,
      );
    });
  }

  Future<void> ttsHandler() async {
    final player = epubPlayerKey.currentState;
    if (player == null) return;
    _panelRevision++;
    setState(() => _currentPage = const TtsWidget());
    await TtsHandler().open(Narration(
      owner: this,
      book: player.book,
      chapter: () => player.chapterTitle,
      locate: player.initTts,
      next: player.ttsNext,
      previous: player.ttsPrev,
      nextSection: player.ttsNextSection,
      previousSection: player.ttsPrevSection,
      collect: (count) =>
          player.ttsCollectDetails(count: count, includeCurrent: true),
      highlight: player.ttsHighlightByCfi,
      clear: () {
        if (player.mounted) player.ttsStop();
      },
    ));
  }

  double _aiChatMaxWidth(BuildContext context) {
    final totalWidth = MediaQuery.sizeOf(context).width;
    final maxByPercentage = totalWidth * 0.65;
    final maxByRemaining = totalWidth - 320;
    final maxWidth = math.min(maxByPercentage, maxByRemaining);
    return math.max(_aiChatMinWidth, maxWidth);
  }

  double _aiChatMaxHeight(BuildContext context) {
    final totalHeight = MediaQuery.sizeOf(context).height;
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
    if (!mounted) return;
    if (_opened || ModalRoute.of(context)?.isActive == false) return;
    _opened = true;
    ReaderRoute.markReady(context);
    unawaited(_maybeShowSyncedProgressNotice());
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
        onPressed: _closeSplit,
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
              _closeSplit();
              _openBookSource(passage);
            },
            initialMessage: null,
            sendImmediate: false,
            trailing: _buildAiChatTrailing(context),
          ),
        ),
      ],
    );
  }

  Future<String> selectionTopic() async {
    final visible = aiChatKey.currentState;
    if (visible != null) return visible.currentTopic;
    final entries = ref.read(aiHistoryProvider).valueOrNull ??
        await AiHistoryStore.readHistory();
    if (!mounted) return '';
    final books = await ref.read(conversationBooksProvider.future);
    final entry = books.resumeTopic(_book.id, entries);
    return entry == null ? '' : ConversationTitle.display(entry);
  }

  Future<void> showAiChat({
    String? content,
    AiReadingQuoteContext? quoteContext,
    bool sendImmediate = false,
  }) async {
    final split = _desktop.splitChat(context);
    if (_desktop.enabled(context) && split) {
      _desktop.showChat(AiChatStream(
        bookId: _book.id,
        bookTitle: _book.title,
        key: aiChatKey,
        readerBook: _book,
        onOpenPassage: _openBookSource,
        initialMessage: content,
        initialQuoteContext: quoteContext,
        sendImmediate: sendImmediate,
      ));
      if (quoteContext != null && !quoteContext.isEmpty) {
        aiChatKey.currentState?.setQuoteContext(quoteContext);
      }
      return;
    }
    if (!split || _reference != null) {
      if (_aiChat != null) {
        setState(() => _aiChat = null);
        _split.value = 0;
      }
      showReaderSheet(
          sheetAnimationStyle: _reduced ? AnimationStyle.noAnimation : null,
          context: navigatorKey.currentContext!,
          isScrollControlled: true,
          showDragHandle: false,
          useSafeArea: true,
          enableDrag: false,
          clipBehavior: Clip.hardEdge,
          builder: (context) => PointerInterceptor(
                child: ReaderPanel(
                  avoidKeyboard: false, // AiChatStream has its own Scaffold.
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: AiChatStream(
                      bookId: _book.id,
                      bookTitle: _book.title,
                      key: _desktop.hasChat ? null : aiChatKey,
                      readerBook: _book,
                      onOpenPassage: (passage) {
                        Navigator.pop(context);
                        _openBookSource(passage);
                      },
                      initialMessage: content,
                      initialQuoteContext: quoteContext,
                      sendImmediate: sendImmediate,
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
                  _closeSplit();
                  _openBookSource(passage);
                },
                initialMessage: content,
                initialQuoteContext: quoteContext,
                sendImmediate: sendImmediate,
                trailing: _buildAiChatTrailing(navigatorKey.currentContext!),
              ),
            ),
          ],
        );
      });
      if (_reduced) {
        _split.value = 1;
      } else {
        _split.forward();
      }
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
    final found = await epubPlayerKey.currentState
        ?.goToCfiVerified(passage.locator, passage.text);
    if (!mounted) return;
    if (found == true) {
      _focusPrimarySource();
    } else {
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
    if (_desktop.showingChat) {
      hideBottomBar();
      _desktop.closeTool();
      return;
    }
    if (_splitOpen) {
      _closeSplit();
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

  Widget _drawer(VoidCallback close) => PointerInterceptor(
        child: Drawer(
          width: math.min(MediaQuery.sizeOf(context).width * .8, 420),
          child: SafeArea(
            child: TocWidget(
              epubPlayerKey: epubPlayerKey,
              hideAppBarAndBottomBar: showOrHideAppBarAndBottomBar,
              closeDrawer: close,
            ),
          ),
        ),
      );

  VoidCallback? get _dismissTop {
    // SelectionPopup owns its nested menus. Capture this choice at build time
    // because all PopScopes on this route receive the same rejected pop.
    final primary = epubPlayerKey.currentState;
    final other = _referenceKey.currentState;
    if (primary?.hasSelection == true || other?.hasSelection == true)
      return null;
    if (!bottomBarOffstage) {
      if (!identical(_currentPage, empty) || _progressDetails) {
        return () {
          _panelRevision++;
          setState(() {
            _currentPage = empty;
            _progressDetails = false;
          });
        };
      }
      return hideBottomBar;
    }
    final overlay = _activePane?.dismissOverlay;
    if (overlay != null) return overlay;
    if (_desktop.open) return _desktop.dismiss;
    if (_splitOpen) return _closeSplit;
    if (_reference != null) return _endCompare;
    return primary?.dismissOverlay;
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    if (_deletedAtOpen) {
      return Scaffold(body: Center(child: Text(l.bookDeleted)));
    }
    final player = epubPlayerKey.currentState;
    final canFind = BookIndex.supports(_book);
    final size = MediaQuery.sizeOf(context);
    final compact = size.width < 365;
    final dismiss = _dismissTop;
    final horizontal = Prefs().aiPanelPosition == AiPanelPositionEnum.right;
    final hasContent = !identical(_currentPage, empty);
    final bottomTranslation = size.width < 600 && size.height >= 440;
    final bookmarkIcon =
        Icon(bookmarkExists ? Icons.bookmark : Icons.bookmark_border);
    void bookmark() {
      if (player == null) return;
      if (bookmarkExists) {
        player.removeBookmarkHere();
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
              Icon(icon, size: AnxUi.toolbarIcon),
              const SizedBox(height: 3),
              Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge),
            ]),
          ),
        );
    Widget controller() => PointerInterceptor(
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
                  SlideTransition(
                    position: _chromeProgress.drive(
                        Tween(begin: const Offset(0, -1), end: Offset.zero)),
                    child: AppBar(
                      titleTextStyle: Theme.of(context).textTheme.titleLarge,
                      title: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Flexible(
                              child: Text(_book.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis)),
                          if (player != null &&
                              (player.translation.active ||
                                  player.translation.canContinue))
                            Flexible(
                                child: Text(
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
                                    color:
                                        Theme.of(context).colorScheme.primary,
                                  ),
                            )),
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
                          popUpAnimationStyle:
                              _reduced ? AnimationStyle.noAnimation : null,
                          tooltip: l.more,
                          icon: const Icon(Icons.more_vert),
                          onSelected: (action) {
                            switch (action) {
                              case 'find':
                                findInBook();
                              case 'index':
                                showReaderIndex(context, _book);
                              case 'cleanup':
                                hideBottomBar();
                                player?.editReplacements();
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
                                    readerDetailsRoute(
                                        (_) => BookDetail(book: widget.book)));
                            }
                          },
                          itemBuilder: (_) => [
                            if (_book.filePath
                                .toLowerCase()
                                .endsWith('.epub')) ...[
                              if (player?.fixedLayout != true)
                                PopupMenuItem(
                                    value: 'focus',
                                    child: ListTile(
                                        contentPadding: EdgeInsets.zero,
                                        leading: const Icon(
                                            Icons.center_focus_strong_outlined),
                                        title: Text(
                                            player?.focusedReading == true
                                                ? l.readerStopFocus
                                                : l.readerFocus))),
                              PopupMenuItem(
                                  value: 'compare',
                                  child: ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      leading: const Icon(
                                          Icons.view_agenda_outlined),
                                      title: Text(l.readerCompare))),
                              PopupMenuItem(
                                  value: 'cleanup',
                                  child: ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      leading: const Icon(
                                          Icons.find_replace_outlined),
                                      title: Text(l.cleanupTitle))),
                            ],
                            if (canFind)
                              PopupMenuItem(
                                  value: 'index',
                                  child: ReaderIndex(book: _book)),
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
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: SlideTransition(
                        position: _chromeProgress.drive(
                            Tween(begin: const Offset(0, 1), end: Offset.zero)),
                        child: BottomSheet(
                          onClosing: () {},
                          enableDrag: false,
                          builder: (context) {
                            final panelBody = SingleChildScrollView(
                              primary: false,
                              child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (hasContent) _currentPage,
                                    if (!hasContent && player != null)
                                      ReaderProgressBar(
                                        pages: _progressDetails &&
                                                Prefs().pageTurnStyle !=
                                                    PageTurn.scroll
                                            ? (
                                                player.chapterCurrentPage,
                                                player.chapterTotalPages
                                              )
                                            : null,
                                        chapter: player.chapterTitle,
                                        progress: player.percentage,
                                        fixedLayout: player.fixedLayout,
                                        onPrevious: player.chapterNavigation
                                            ? player.prevChapter
                                            : null,
                                        onNext: player.chapterNavigation
                                            ? player.nextChapter
                                            : null,
                                        onSeek: player.goToPercentage,
                                      ),
                                    if (bottomTranslation &&
                                        !hasContent &&
                                        player != null)
                                      ReaderTranslationButton(
                                        quickRow: true,
                                        book: _book,
                                        session: player.translation,
                                        onChanged: player.applyTranslation,
                                      ),
                                  ]),
                            );
                            return SafeArea(
                              top: false,
                              minimum: EdgeInsets.only(
                                bottom: MediaQuery.systemGestureInsetsOf(
                                        context)
                                    .bottom,
                              ),
                              child: Container(
                                constraints:
                                    const BoxConstraints(maxWidth: 600),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: _reduced
                                          ? panelBody
                                          : AnimatedSize(
                                              alignment: Alignment.bottomCenter,
                                              duration: const Duration(
                                                  milliseconds: 160),
                                              curve: Curves.easeOutCubic,
                                              child: panelBody,
                                            ),
                                    ),
                                    Row(children: [
                                      tool(Icons.toc, l.readingContents,
                                          tocHandler),
                                      tool(Icons.edit_note_outlined,
                                          l.navBarNotes, noteHandler),
                                      tool(Icons.data_usage, l.readerProgress,
                                          progressHandler),
                                      tool(Icons.palette_outlined,
                                          l.readingPageStyle, styleHandler),
                                      tool(Icons.headphones_outlined,
                                          l.contextMenuNarrate, ttsHandler),
                                    ]),
                                  ],
                                ),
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
        );

    return PopScope(
        canPop: dismiss == null,
        onPopInvokedWithResult: (popped, _) {
          if (popped || (dismiss == null && !directoryOpen)) return;
          // Scaffold drawers (also inside split chat) register local history.
          if (ModalRoute.of(context)?.willHandlePopInternally == true) {
            Navigator.pop(context);
            return;
          }
          if (!directoryOpen) dismiss?.call();
        },
        child: Scaffold(
          key: _scaffoldKey,
          resizeToAvoidBottomInset: false,
          drawerScrimColor: const Color(0x47000000),
          onDrawerChanged: _directory.onDrawerChanged,
          drawerEdgeDragWidth: ReaderDrawerGuard.edgeWidth(context),
          drawer: _reduced || _desktop.enabled(context)
              ? null
              : _directory.surface(
                  _drawer(() => _scaffoldKey.currentState?.closeDrawer()),
                  modal: false,
                ),
          drawerEnableOpenDragGesture: player?.hasSelection != true &&
              _referenceKey.currentState?.hasSelection != true,
          body: ReaderDesktop(
            controller: _desktop,
            protectViewport: _reference != null,
            directory: (navigate) => _drawer(() {
              _activatePane(false);
              navigate();
            }),
            onOpenChat: showAiChat,
            notes: (_) => ReadingNotes(
              book: _book,
              onOpenSource: (note) {
                hideBottomBar();
                final text = noteSourceText(note);
                if (text == null) {
                  _focusPrimarySource();
                  epubPlayerKey.currentState?.goToCfi(note.cfi);
                } else {
                  _openBookSource(BookPassage(
                      text: text, chapter: note.chapter, locator: note.cfi));
                }
              },
            ),
            child: Stack(
            children: [
              Flex(
                direction: horizontal ? Axis.horizontal : Axis.vertical,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: MouseRegion(
                      onHover: (PointerHoverEvent detail) {
                        if (directoryOpen || !Prefs().showMenuOnHover) return;
                        var y = detail.position.dy;
                        if (y < 30 || y > size.height - 30) {
                          showOrHideAppBarAndBottomBar(true);
                        }
                      },
                      child: Focus(
                        focusNode: _readerFocusNode,
                        onKeyEvent: _handleReaderKeyEvent,
                        child: Stack(
                          children: [
                            Positioned.fill(
                                child: _directory.protect(_panes(EpubPlayer(
                              key: epubPlayerKey,
                              book: _book,
                              cfi: widget.cfi,
                              resumeAtCfi: widget.resumeAtCfi,
                              initialTargetText: widget.targetText,
                              showOrHideAppBarAndBottomBar:
                                  showOrHideAppBarAndBottomBar,
                              onLoadEnd: onLoadEnd,
                              initialThemes: widget.initialThemes,
                              updateParent: updateState,
                            )))),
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
                    IgnorePointer(
                      ignoring: !_splitOpen,
                      child: SizeTransition(
                        sizeFactor: _splitProgress,
                        axis: horizontal ? Axis.horizontal : Axis.vertical,
                        alignment: AlignmentDirectional.bottomEnd,
                        child: Flex(
                          direction:
                              horizontal ? Axis.horizontal : Axis.vertical,
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onHorizontalDragStart: horizontal
                                  ? (d) =>
                                      _beginAiChatResize(d.globalPosition.dx)
                                  : null,
                              onHorizontalDragUpdate: horizontal
                                  ? (d) => _applyAiChatResizeDelta(
                                      d.delta.dx, context)
                                  : null,
                              onHorizontalDragEnd:
                                  horizontal ? (_) => _endAiChatResize() : null,
                              onHorizontalDragCancel:
                                  horizontal ? _endAiChatResize : null,
                              onVerticalDragStart: horizontal
                                  ? null
                                  : (d) => _beginAiChatResizeVertical(
                                      d.globalPosition.dy),
                              onVerticalDragUpdate: horizontal
                                  ? null
                                  : (d) => _applyAiChatResizeDeltaVertical(
                                      d.delta.dy, context),
                              onVerticalDragEnd:
                                  horizontal ? null : (_) => _endAiChatResize(),
                              onVerticalDragCancel:
                                  horizontal ? null : _endAiChatResize,
                              child: MouseRegion(
                                cursor: horizontal
                                    ? SystemMouseCursors.resizeColumn
                                    : SystemMouseCursors.resizeRow,
                                child: horizontal
                                    ? const VerticalDivider(
                                        width: 24, thickness: 2)
                                    : const Divider(height: 24, thickness: 2),
                              ),
                            ),
                            SizedBox(
                              key: const ValueKey('ai-chat-panel'),
                              width: horizontal
                                  ? math.min(
                                      _aiChatWidth, _aiChatMaxWidth(context))
                                  : null,
                              height: horizontal
                                  ? null
                                  : math.min(
                                      _aiChatHeight, _aiChatMaxHeight(context)),
                              child: _aiChat,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
              Positioned(
                right: 16,
                bottom: 24 + readerNavigationInset(context),
                child: IgnorePointer(
                  ignoring: !bottomBarOffstage,
                  child: FadeTransition(
                    opacity: ReverseAnimation(_chromeProgress),
                    child: const TtsFab(),
                  ),
                ),
              ),
              if (!bottomBarOffstage || !_chrome.isDismissed)
                Positioned.fill(
                  child: IgnorePointer(
                    ignoring: bottomBarOffstage,
                    child: FadeTransition(
                        opacity: _chromeProgress, child: controller()),
                  ),
                ),
            ],
          ),
          ),
        ));
  }
}
