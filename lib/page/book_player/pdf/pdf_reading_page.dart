import 'package:anx_reader/widgets/reading_page/reader_desktop.dart';
import 'package:anx_reader/widgets/reading_page/epub_page_input.dart' show readerIsEditingText;
import 'package:anx_reader/widgets/reading_page/progress_notice.dart';
import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/page_turn_mode.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_color_filters.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_keyboard_handler.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_progress_guard.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_selection.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_session.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_sheet.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_page_source.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_navigation.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_capture_overlay.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_thumbnail_grid.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_tts_adapter.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/pdf/pdf_margin_cropper.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/coordinates_to_part.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/reading_session.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/ui/status_bar.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/diagram.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/types_and_icons.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/reading_page/notes_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

enum _PdfBottomPanelType { none, notes, progress, style, tts }

class _FlatOutlineEntry {
  const _FlatOutlineEntry({
    required this.title,
    required this.href,
    required this.pageNumber,
    this.dest,
  });

  final String title;
  final String href;
  final int pageNumber;
  final PdfDest? dest;
}

class PdfReadingPage extends ConsumerStatefulWidget {
  const PdfReadingPage({
    super.key,
    required this.book,
    this.cfi,
    this.resumeAtCfi = false,
    this.targetText,
    required this.initialThemes,
    this.heroTag,
  });

  final Book book;
  final String? cfi;
  final bool resumeAtCfi;
  final String? targetText;
  final List<ReadTheme> initialThemes;
  final String? heroTag;

  @override
  ConsumerState<PdfReadingPage> createState() => PdfReadingPageState();
}

class PdfReadingPageState extends ConsumerState<PdfReadingPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin
    implements ActiveReaderBridge {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey _viewerKey = GlobalKey();
  final GlobalKey _pdfViewerInnerKey = GlobalKey();
  final GlobalKey _captureBoundaryKey = GlobalKey();
  final PdfViewerController _pdfController = PdfViewerController();
  late final TrackingPdfTextSearchSession _searchSession;
  late final PdfAnnotationManager _annotationManager;
  late final PdfTtsAdapter _ttsAdapter;
  final FocusNode _readerFocusNode = FocusNode(debugLabel: 'pdf_reader_focus');
  late final _desktop = ReaderDesktopController(
    changed: () => setState(() {}),
    hideChrome: () {
      if (!_chromeHidden) _toggleChrome(false);
    },
    focusReader: _readerFocusNode.requestFocus,
    closeChatHistory: () => _aiChatKey.currentState?.dismissHistory() ?? false,
  );
  final Object _persistenceSessionToken = Object();

  late Book _book;
  late PdfConfig _pdfConfig;
  late final PdfProgressSaveGuard _progressGuard;
  // Writes may finish after the reader or its original shelf has gone away.
  // Invalidate only the current shelf in the scope that opened this PDF.
  late final ProviderContainer _libraryScope;

  PdfDocument? _document;
  bool _isDocumentReady = false;
  bool _exitCommitScheduled = false;
  bool _sessionPersistedData = false;
  int _currentPage = 1;
  int _totalPages = 0;
  double _homeZoom = 1.0;

  // Explicit search UI state & timing metrics
  final _searchStatus = ValueNotifier(PdfSearchUiStatus.idle);
  String? _searchErrorMessage;
  bool _searchCancelledByUser = false;
  Stopwatch? _searchStopwatch;
  int? _firstSearchMatchMs;

  List<_FlatOutlineEntry> _flatOutline = const [];
  final Map<String, PdfDest> _outlineDestByHref = {};
  String _chapterTitle = '';
  String _chapterHref = '';

  // Navigation history stack (for internal link / TOC jumps)
  final PdfNavigationHistory _navHistory = PdfNavigationHistory();
  bool _showHistoryCapsule = false;

  // UI chrome state
  bool _chromeHidden = true;
  final _directory = ReaderDrawerGuard();
  bool get _drawerOpen => _directory.blocked;
  bool _hasSelection = false;
  final _selectionResults = PdfSelectionResults();
  _PdfBottomPanelType _activePanel = _PdfBottomPanelType.none;
  int _drawerFocusSearchToken = 0;
  final _readingTime = ForegroundReadingTime();
  bool _readingStarted = false;
  Future<void>? _openWrite;
  bool _foreground = true;
  Timer? _awakeTimer;
  Timer? _progressSaveTimer;
  Timer? _searchSyncTimer;

  // Existing annotation tap context menu state
  BookNote? _tappedNote;
  Offset? _tappedNoteAnchor;
  double? _tappedNoteBottomY;

  // Phase 3 / Enhanced PDF features: region capture, full-screen reflow, odd/even crop cache
  bool _isRegionCaptureActive = false;
  PdfOcrSession? _ocr;
  Set<int>? _ocrFiles;
  int _ocrRevision = 0;
  Timer? _ocrRefresh;
  OcrSelection? _ocrSelection;
  int _overlayRequest = 0;
  bool _isReflowMode = false;
  final PdfOddEvenCropCache _cropCache = PdfOddEvenCropCache();
  int _cropApplyToken = 0;

  // AI chat panel state
  Widget? _aiChat;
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

  void _closeSplit() {
    if (_reduceMotion || _split.value == 0) {
      _split.value = 0;
      setState(() => _aiChat = null);
    } else {
      setState(() {
        _split.reverse();
      });
    }
    _readerFocusNode.requestFocus();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduceMotion && _split.isAnimating) _split.value = _splitOpen ? 1 : 0;
  }

  final GlobalKey<AiChatStreamState> _aiChatKey =
      GlobalKey<AiChatStreamState>();
  static const double _aiChatMinWidth = 240;
  static const double _aiChatMinHeight = 200;
  late double _aiChatWidth;
  late double _aiChatHeight;

  @override
  Book get book => _book;

  @override
  String get chapterTitle =>
      _chapterTitle.isNotEmpty ? _chapterTitle : 'Page $_currentPage';

  double get _percentage =>
      _totalPages > 0 ? (_currentPage / _totalPages).clamp(0.0, 1.0) : 0.0;

  @override
  void initState() {
    super.initState();
    _book = widget.book;
    _pdfConfig = Prefs().pdfConfigForBook(_book.id);
    final pendingProgress =
        PdfPersistenceCoordinator.instance.pendingProgressForBook(_book.id);
    _progressGuard = PdfProgressSaveGuard(
      rawLastReadPosition:
          pendingProgress?.lastReadPosition ?? widget.book.lastReadPosition,
      targetedCfi: widget.cfi,
    );
    _libraryScope = ProviderScope.containerOf(context, listen: false);
    _currentPage = _progressGuard.initialPageNumber;
    _aiChatWidth = Prefs().aiPanelWidth;
    _aiChatHeight = Prefs().aiPanelHeight;

    _annotationManager = PdfAnnotationManager();
    _annotationManager.addListener(_onAnnotationsUpdated);

    _searchSession = TrackingPdfTextSearchSession(
      _pdfController,
      contextLength: 60,
      useCompactText: true,
      loadOcrPage: _savedOcr,
      onNavigateToMatch: (controller, match) => match.bounds.isEmpty
          ? controller.goToPage(
              pageNumber: match.pageNumber, duration: Duration.zero)
          : controller.ensureVisible(
              controller.calcRectForRectInsidePage(
                  pageNumber: match.pageNumber, rect: match.bounds),
              margin: 50,
              duration: Duration.zero,
            ),
    );
    _searchSession.addListener(_onSearchSessionChanged);
    OcrStore.textChanges.addListener(_onOcrChanged);

    _ttsAdapter = PdfTtsAdapter(
      annotationManager: _annotationManager,
      getDocument: () => _document,
      getCurrentPage: () => _currentPage,
      loadOcrPage: _savedOcr,
      // Tickers stop with the screen off. Narration must not await a
      // page transition animation before it can read the next sentence.
      onGoToPage: (page) async {
        if (!_pdfController.isReady) return;
        _progressGuard.onPageChanged(page, explicitUserAction: true);
        await _pdfController.goToPage(
            pageNumber: page, duration: Duration.zero);
      },
      onEnsureRectVisible: (page, rect) async {
        if (!_pdfController.isReady) return;
        await _pdfController.goToRectInsidePage(
          pageNumber: page,
          rect: rect,
          duration: Duration.zero,
          anchor: PdfPageAnchor.center,
        );
      },
    );

    ActiveReaderRegistry.attach(this);
    PdfPersistenceCoordinator.instance.registerActiveSession(
      _persistenceSessionToken,
      _capturePersistenceSnapshot,
    );
    if (pendingProgress != null ||
        PdfPersistenceCoordinator.instance
                .pendingReadingTimeForBook(_book.id) !=
            null) {
      // Retry any cross-page pending SQLite writes retained from a previous exit.
      unawaited(PdfPersistenceCoordinator.instance.flushAll());
    }
    WidgetsBinding.instance.addObserver(this);

    ReaderSystemBars.enter(this, immersive: Prefs().hideStatusBar);
    _setAwakeTimer(Prefs().awakeTime);

    _loadInitialAnnotations();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _readerFocusNode.requestFocus();
      }
    });
  }

  final _progressNotice = ReaderProgressNotice();

  Future<void> _maybeShowSyncedProgressNotice() async {
    try {
      final notice = await Sync().takeProgressNoticeForBook(_book);
      if (!mounted || notice == null) return;
      _progressNotice.show(context, notice, (position) {
        final page =
            PdfLocator.extractPageNumber(position, maxPage: _totalPages);
        if (page != null) _goToPageInternal(page);
      });
    } catch (_) {}
  }

  Future<void> _loadInitialAnnotations() async {
    try {
      final notes = await bookNoteDao.selectBookNotesByBookId(_book.id);
      if (!mounted) return;
      _annotationManager.setNotes(notes);
    } catch (e, s) {
      AnxLog.warning('PdfReadingPage: failed to load book notes: $e', s);
    }
  }

  void _onAnnotationsUpdated() {
    if (_pdfController.isReady) {
      _pdfController.invalidate();
    }
  }

  Future<void> _setAwakeTimer(int minutes) async {
    _awakeTimer?.cancel();
    _awakeTimer = null;
    WakelockPlus.enable();
    if (minutes <= 0) return;
    _awakeTimer = Timer(Duration(minutes: minutes), () {
      WakelockPlus.disable();
      _awakeTimer = null;
    });
  }

  void _resetAwakeTimer() {
    _setAwakeTimer(Prefs().awakeTime);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (_exitCommitScheduled) return;
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      if (_readingStarted) _readingTime.start();
    } else {
      // flushAll captures synchronously before enqueuing the SQLite write.
      unawaited(PdfPersistenceCoordinator.instance.flushAll());
    }
  }

  /// Synchronously hands off any dirty reading progress and accumulated reading
  /// time to the app-level [PdfPersistenceCoordinator] without mutating [_book]
  /// until SQLite confirms the write.
  PdfActiveSessionSnapshot _capturePersistenceSnapshot() {
    PendingPdfReadingTime? readingTime;
    if (!_progressGuard.isPasswordCancelled) {
      final session = _readingTime.take(finish: !_foreground);
      if (session != null) {
        readingTime = PendingPdfReadingTime(
          bookId: _book.id,
          readingSeconds: session.seconds,
          startedAt: session.start,
        );
      }
    }

    PendingPdfProgress? progress;
    if (_readingStarted && _progressGuard.needsPersistence) {
      final pageToSave = _progressGuard.currentPage;
      final encodedCfi = PdfLocator.encodePageCfi(pageToSave);
      final pct = _progressGuard.readingPercentage;
      progress = PendingPdfProgress(
        book: _book,
        pageNumber: pageToSave,
        lastReadPosition: encodedCfi,
        readingPercentage: pct,
        updateTime: DateTime.now(),
        onCommitted: () {
          _sessionPersistedData = true;
          _progressGuard.markSaveSucceeded(pageToSave);
          _libraryScope.invalidate(bookListProvider);
        },
      );
    }

    return PdfActiveSessionSnapshot(
      progress: progress,
      readingTime: readingTime,
    );
  }

  void _scheduleProgressSave() {
    if (!_progressGuard.shouldPersistProgress) return;
    if (!_readingStarted) {
      // An already visible reference may be promoted in place. There may
      // be no further paint notification before the reader is closed.
      if (_pdfController.isReady) _revealPaintedPage();
      return;
    }
    _progressSaveTimer?.cancel();
    _progressSaveTimer = Timer(
      const Duration(milliseconds: 600),
      () => unawaited(PdfPersistenceCoordinator.instance.flushAll()),
    );
  }

  /// Called once the route has actually popped (top back button, Android system
  /// back, iOS native edge-swipe back, or password cancel). Preserves native
  /// route gestures while handing pending state to the app-level coordinator
  /// (so retry state survives page disposal) and coalescing updates to the connected library.
  void _onRoutePopped() {
    if (_exitCommitScheduled) return;
    _exitCommitScheduled = true;
    _overlayRequest++;
    _cropApplyToken++;
    _ocr?.dispose();
    _ocr = null;

    _progressSaveTimer?.cancel();
    _foreground = false;

    final wasPasswordCancelled = _progressGuard.isPasswordCancelled;
    final finalSnapshot = _capturePersistenceSnapshot();
    if (finalSnapshot.progress != null) {
      PdfPersistenceCoordinator.instance
          .recordPendingProgress(finalSnapshot.progress!);
    }
    if (finalSnapshot.readingTime != null) {
      PdfPersistenceCoordinator.instance
          .recordPendingReadingTime(finalSnapshot.readingTime!);
    }
    PdfPersistenceCoordinator.instance
        .unregisterActiveSession(_persistenceSessionToken);

    unawaited(
      _finalizeExitPersistence(wasPasswordCancelled: wasPasswordCancelled),
    );
  }

  Future<void> _finalizeExitPersistence({
    required bool wasPasswordCancelled,
  }) async {
    try {
      await TtsHandler().close(this);
    } catch (_) {}

    await _openWrite;
    final flushResult = await PdfPersistenceCoordinator.instance.flushAll();
    if (flushResult.wroteAnyData) {
      _sessionPersistedData = true;
    }
    if (!wasPasswordCancelled &&
        flushResult.allSucceeded &&
        _sessionPersistedData) {
      try {
        await Sync().syncData(
          SyncDirection.upload,
          null,
          trigger: SyncTrigger.auto,
        );
      } catch (e, s) {
        AnxLog.warning('PdfReadingPage: post-exit library sync failed: $e', s);
      }
    }
  }

  void _handleBackNavigation() {
    if (mounted) {
      // The explicit toolbar arrow closes the book. System Back and Escape
      // dismiss one layer via _dismissOverlay instead.
      Navigator.of(context).pop();
    }
  }

  @override
  void dispose() {
    unawaited(TtsHandler().close(this));
    ActiveReaderRegistry.detach(this);
    WidgetsBinding.instance.removeObserver(this);
    _awakeTimer?.cancel();
    _progressSaveTimer?.cancel();
    _searchSyncTimer?.cancel();
    WakelockPlus.disable();
    ReaderSystemBars.leave(this);
    _pdfController.visibleRenderState.removeListener(_revealPaintedPage);
    _ocrRefresh?.cancel();
    OcrStore.textChanges.removeListener(_onOcrChanged);
    _searchSession.removeListener(_onSearchSessionChanged);
    _searchSession.dispose();
    _searchStatus.dispose();
    _annotationManager.removeListener(_onAnnotationsUpdated);
    _annotationManager.dispose();
    _readerFocusNode.dispose();
    _split.dispose();

    // Ensure exit commit runs even if popped without PopScope callback.
    _onRoutePopped();
    super.dispose();
  }

  // ==================== Document Ready & Outline ====================

  void _revealPaintedPage() {
    if (!mounted || _exitCommitScheduled) return;
    final visible = _pdfController.visibleRenderState;
    if (visible.value == PdfVisibleRenderState.ready ||
        visible.value == PdfVisibleRenderState.failed) {
      ReaderRoute.markReady(context);
    }
    if (_readingStarted ||
        visible.value != PdfVisibleRenderState.ready ||
        !_progressGuard.canRecordVisit) {
      return;
    }
    visible.removeListener(_revealPaintedPage);
    _readingStarted = true;
    if (_foreground) _readingTime.start();
    if (!_progressGuard.needsPersistence) {
      _openWrite = _recordOpen();
    } else {
      _scheduleProgressSave();
    }
  }

  Future<void> _recordOpen() async {
    try {
      if (!await bookDao.recordReadingOpen(_book, DateTime.now())) return;
      _sessionPersistedData = true;
      _libraryScope.invalidate(bookListProvider);
    } catch (e, s) {
      AnxLog.warning('PdfReadingPage: last read update failed: $e', s);
    }
  }

  Future<void> _onViewerReady(
    PdfDocument document,
    PdfViewerController controller,
  ) async {
    if (!mounted || _exitCommitScheduled) return;
    final initialCrop = _cropApplyToken;
    _document = document;
    _totalPages = document.pages.length;
    _homeZoom = controller.currentZoom;
    _annotationManager.attachDocument(document);

    final targetPage = _progressGuard.onDocumentReady(_totalPages);
    setState(() {
      _isDocumentReady = _totalPages > 0;
      _currentPage = targetPage;
    });

    if (controller.pageNumber != targetPage && _totalPages > 0) {
      await controller.goToPage(
        pageNumber: targetPage,
        duration: Duration.zero,
      );
    }

    if (!mounted || _exitCommitScheduled) return;
    // If opened with a selection or region anchor (from note/search), resolve
    // via the exact same safe resolution pipeline used by rendering. Page-only
    // bookmark CFIs (`epubcfi(/6/N)`) are already positioned by `goToPage` above.
    if (_progressGuard.isTargetedOpen && widget.cfi != null) {
      final rawTarget = widget.cfi!;
      if (PdfLocator.decodeSelectionAnchor(rawTarget, maxPage: _totalPages) !=
              null ||
          PdfLocator.decodeRegionAnchor(rawTarget, maxPage: _totalPages) !=
              null ||
          PdfLocator.decodeOcrAnchor(rawTarget, maxPage: _totalPages) != null) {
        await _jumpToSelectionLocation(
          rawTarget,
          recordHistory: false,
          promoteReading: widget.resumeAtCfi,
          passageText: widget.targetText,
        );
        if (!mounted) return;
      } else if (widget.resumeAtCfi &&
          widget.targetText == null &&
          PdfLocator.extractPageNumber(rawTarget, maxPage: _totalPages) !=
              null) {
        _progressGuard.promoteTarget(explicitlyRequested: true);
      }
    }

    if (!mounted || _exitCommitScheduled) return;
    // Viewer initialization precedes painting, especially on cold opens.
    if (!_readingStarted) {
      controller.visibleRenderState.addListener(_revealPaintedPage);
      _revealPaintedPage();
    }
    if (_isDocumentReady) unawaited(_maybeShowSyncedProgressNotice());
    _registerChapterContentBridge();
    if (EnvVar.enableAIFeature && _isDocumentReady) {
      unawaited(BookIndex.instance.warmUp(_book));
    }
    if (_cropEnabled && initialCrop == _cropApplyToken) {
      unawaited(_applyMarginCropForPage(_currentPage));
    }
    await _loadOutline(document);
    if (mounted && !_exitCommitScheduled) {
      _updateCurrentChapterAndReadingState();
    }
  }

  Future<void> _loadOutline(PdfDocument document) async {
    try {
      final outlineNodes = await document.loadOutline();
      if (!mounted || _exitCommitScheduled) return;
      final flat = <_FlatOutlineEntry>[];
      _outlineDestByHref.clear();
      int counter = 0;

      List<TocItem> mapNodes(List<PdfOutlineNode> nodes, int level) {
        final list = <TocItem>[];
        for (final node in nodes) {
          final id = 'pdf_toc_${counter++}';
          final dest = node.dest;
          final pageNum = dest?.pageNumber ?? 0;
          final href = pageNum > 0
              ? PdfLocator.encodeDestHref(pageNum)
              : 'pdf-dest:p=1&id=$id';
          if (dest != null) {
            _outlineDestByHref[href] = dest;
          }
          if (pageNum > 0) {
            flat.add(
              _FlatOutlineEntry(
                title: node.title,
                href: href,
                pageNumber: pageNum,
                dest: dest,
              ),
            );
          }
          final startPct = (_totalPages > 0 && pageNum > 0)
              ? ((pageNum - 1) / _totalPages).clamp(0.0, 1.0)
              : 0.0;
          list.add(
            TocItem(
              id: id,
              href: href,
              label: node.title,
              level: level,
              startPage: pageNum,
              startPercentage: startPct,
              subitems: mapNodes(node.children, level + 1),
            ),
          );
        }
        return list;
      }

      final tocItems = mapNodes(outlineNodes, 0);
      flat.sort((a, b) => a.pageNumber.compareTo(b.pageNumber));
      _flatOutline = flat;
      ref.read(bookTocProvider.notifier).setToc(tocItems, bookId: _book.id);
    } catch (e, s) {
      AnxLog.warning('PdfReadingPage: loadOutline failed: $e', s);
      if (mounted && !_exitCommitScheduled) {
        ref.read(bookTocProvider.notifier).setToc(const [], bookId: _book.id);
      }
    }
  }

  void _onPageChanged(int? pageNumber) {
    if (!mounted ||
        _exitCommitScheduled ||
        pageNumber == null ||
        pageNumber < 1) {
      return;
    }
    if (_totalPages > 0 && pageNumber > _totalPages) return;
    if (_currentPage == pageNumber && _progressGuard.isDocumentReady) return;
    final actualPage = _pdfController.pageNumber;
    final manualTurn = _ttsAdapter.onReaderPageChanged(
      pageNumber,
      actualPageNumber: actualPage,
    );
    // A delayed callback must not restore either audio or the saved position.
    if (actualPage != null && pageNumber != actualPage) return;
    if (manualTurn) unawaited(TtsHandler().close(this));

    _progressGuard.onPageChanged(pageNumber);
    _overlayRequest++;
    _ocrSelection = null;
    setState(() {
      _currentPage = pageNumber;
    });
    _updateCurrentChapterAndReadingState();
    _scheduleProgressSave();
    if (_cropEnabled) {
      // pdfrx can report intermediate pages while animating a jump. setZoom
      // cancels that animation, so only frame the settled destination.
      final token = ++_cropApplyToken;
      Future<void>.delayed(
          _reduceMotion ? Duration.zero : const Duration(milliseconds: 250),
          () {
        if (mounted && token == _cropApplyToken && _cropEnabled) {
          unawaited(_applyMarginCropForPage(pageNumber));
        }
      });
    }
  }

  void _updateCurrentChapterAndReadingState() {
    _FlatOutlineEntry? active;
    for (final entry in _flatOutline) {
      if (entry.pageNumber <= _currentPage) {
        active = entry;
      } else {
        break;
      }
    }
    final resolvedTitle = active?.title.trim().isNotEmpty == true
        ? active!.title.trim()
        : 'Page $_currentPage';
    final resolvedHref =
        active?.href ?? PdfLocator.encodeDestHref(_currentPage);

    if (mounted) {
      setState(() {
        _chapterTitle = resolvedTitle;
        _chapterHref = resolvedHref;
      });
    } else {
      _chapterTitle = resolvedTitle;
      _chapterHref = resolvedHref;
    }

    if (mounted) {
      ref.read(currentReadingProvider.notifier).update(
            cfi: PdfLocator.encodePageCfi(_currentPage),
            percentage: _percentage,
            chapterTitle: resolvedTitle,
            chapterHref: resolvedHref,
            chapterCurrentPage: _currentPage,
            chapterTotalPages: _totalPages,
          );
    }
  }

  // ==================== AI Chapter Content Bridge ====================

  void _registerChapterContentBridge() {
    ref.read(chapterContentBridgeProvider.notifier).state =
        ChapterContentHandlers(
      fetchCurrentChapter: ({int? maxCharacters}) => _extractCurrentChapterText(
        maxCharacters: maxCharacters,
        includeScannedHintForAi: true,
      ),
      fetchChapterByHref: (href, {int? maxCharacters}) =>
          _extractChapterTextByHref(
        href,
        maxCharacters: maxCharacters,
        includeScannedHintForAi: true,
      ),
    );
  }

  Future<String> _extractCurrentChapterText({
    int? maxCharacters,
    bool includeScannedHintForAi = false,
  }) async {
    final doc = _document;
    if (doc == null || _totalPages <= 0) return '';

    int startPage = _currentPage;
    int endPage = _currentPage;

    if (_flatOutline.isNotEmpty) {
      int activeIdx = -1;
      for (int i = 0; i < _flatOutline.length; i++) {
        if (_flatOutline[i].pageNumber <= _currentPage) {
          activeIdx = i;
        } else {
          break;
        }
      }
      if (activeIdx >= 0) {
        startPage = _flatOutline[activeIdx].pageNumber;
        final nextPage = activeIdx + 1 < _flatOutline.length
            ? _flatOutline[activeIdx + 1].pageNumber - 1
            : _totalPages;
        endPage = math.max(startPage, nextPage);
      }
    } else {
      startPage = math.max(1, _currentPage - 1);
      endPage = math.min(_totalPages, _currentPage + 2);
    }

    // Cap page span so huge outline-less sections cannot stall extraction.
    const maxPagesPerExtract = 15;
    if (endPage - startPage + 1 > maxPagesPerExtract) {
      startPage = math.max(startPage, _currentPage - 2);
      endPage = math.min(_totalPages, startPage + maxPagesPerExtract - 1);
    }

    return _extractPageRangeText(
      startPage,
      endPage,
      maxCharacters: maxCharacters ?? 12000,
      includeScannedHintForAi: includeScannedHintForAi,
    );
  }

  Future<String> _extractChapterTextByHref(
    String href, {
    int? maxCharacters,
    bool includeScannedHintForAi = false,
  }) async {
    if (_document == null || _totalPages <= 0) return '';
    final page = PdfLocator.extractPageNumber(href, maxPage: _totalPages);
    if (page == null) return '';

    int endPage = math.min(_totalPages, page + 4);
    final idx = _flatOutline.indexWhere((e) => e.href == href);
    if (idx >= 0 && idx + 1 < _flatOutline.length) {
      final nextStart = _flatOutline[idx + 1].pageNumber - 1;
      endPage = math.min(math.max(page, nextStart), page + 14);
    }

    return _extractPageRangeText(
      page,
      endPage,
      maxCharacters: maxCharacters ?? 12000,
      includeScannedHintForAi: includeScannedHintForAi,
    );
  }

  Future<String> _extractPageRangeText(
    int startPage,
    int endPage, {
    int? maxCharacters,
    bool includeScannedHintForAi = false,
  }) async {
    final buf = StringBuffer();
    for (int p = startPage; p <= endPage; p++) {
      final text = (await _pageText(p)).trim();
      if (text.isEmpty) continue;
      if (buf.isNotEmpty) buf.write('\n\n');
      buf.write('[Page $p]\n');
      buf.write(text);
      if (maxCharacters != null && buf.length >= maxCharacters) {
        return buf.toString().substring(0, maxCharacters);
      }
    }
    if (buf.isEmpty && includeScannedHintForAi) {
      return '[Scanned PDF: pages $startPage-$endPage contain no extractable text layer. '
          'Inform the user that this section is image-only and invite them to use '
          'Area Note / Capture to attach a screenshot for visual analysis.]';
    }
    return buf.toString();
  }

  // ==================== Navigation & History ====================

  void _pushHistory(int fromPage) {
    _navHistory.push(fromPage);
    if (mounted && _navHistory.hasHistory) {
      setState(() => _showHistoryCapsule = true);
    }
  }

  Future<void> _goBackHistory() async {
    if (!_pdfController.isReady) return;
    final target = _navHistory.popBack(_currentPage);
    if (target == null) return;
    await _goToPageInternal(target, recordHistory: false);
    if (mounted) {
      setState(() {
        _showHistoryCapsule = _navHistory.hasHistory;
      });
    }
  }

  Future<void> _goForwardHistory() async {
    if (!_pdfController.isReady) return;
    final target = _navHistory.popForward(_currentPage);
    if (target == null) return;
    await _goToPageInternal(target, recordHistory: false);
    if (mounted) {
      setState(() {
        _showHistoryCapsule = _navHistory.hasHistory;
      });
    }
  }

  Future<void> _goToPageInternal(
    int pageNumber, {
    bool recordHistory = true,
    bool explicitUserAction = true,
  }) async {
    if (!_pdfController.isReady || _totalPages <= 0) return;
    final clamped = pageNumber.clamp(1, _totalPages);
    if (explicitUserAction) {
      _progressGuard.onPageChanged(clamped, explicitUserAction: true);
    }
    if (recordHistory && (clamped - _currentPage).abs() > 1) {
      _pushHistory(_currentPage);
    }
    await _pdfController.goToPage(
        pageNumber: clamped, duration: _navigationDuration);
  }

  Future<void> _goToHref(String href) async {
    if (!_pdfController.isReady || _totalPages <= 0) return;
    final dest = _outlineDestByHref[href];
    if (dest != null) {
      _progressGuard.onPageChanged(dest.pageNumber, explicitUserAction: true);
      if ((dest.pageNumber - _currentPage).abs() > 1) {
        _pushHistory(_currentPage);
      }
      await _pdfController.goToDest(dest, duration: _navigationDuration);
      return;
    }
    final page = PdfLocator.extractPageNumber(href, maxPage: _totalPages);
    if (page != null) {
      await _goToPageInternal(page);
    }
  }

  void _prevPage() {
    if (!_pdfController.isReady || _totalPages <= 0) return;
    final step = _pdfConfig.viewMode == PdfViewMode.facingPages ? 2 : 1;
    final target = (_currentPage - step).clamp(1, _totalPages);
    if (target != _currentPage) {
      _progressGuard.onPageChanged(target, explicitUserAction: true);
      _pdfController.goToPage(
          pageNumber: target, duration: _navigationDuration);
    }
  }

  void _nextPage() {
    if (!_pdfController.isReady || _totalPages <= 0) return;
    final step = _pdfConfig.viewMode == PdfViewMode.facingPages ? 2 : 1;
    final target = (_currentPage + step).clamp(1, _totalPages);
    if (target != _currentPage) {
      _progressGuard.onPageChanged(target, explicitUserAction: true);
      _pdfController.goToPage(
          pageNumber: target, duration: _navigationDuration);
    }
  }

  void _prevChapter() {
    if (_flatOutline.isEmpty) {
      _prevPage();
      return;
    }
    for (int i = _flatOutline.length - 1; i >= 0; i--) {
      if (_flatOutline[i].pageNumber < _currentPage) {
        _goToHref(_flatOutline[i].href);
        return;
      }
    }
    _goToPageInternal(1);
  }

  void _nextChapter() {
    if (_flatOutline.isEmpty) {
      _nextPage();
      return;
    }
    for (final entry in _flatOutline) {
      if (entry.pageNumber > _currentPage) {
        _goToHref(entry.href);
        return;
      }
    }
    _goToPageInternal(_totalPages);
  }

  // ==================== Search Sync ====================

  void _startSearch(String query) {
    if (!_isDocumentReady) return;
    _searchCancelledByUser = false;
    _searchErrorMessage = null;
    _firstSearchMatchMs = null;
    _searchStopwatch = Stopwatch()..start();

    _searchStatus.value = PdfSearchUiStatus.searching;
    ref.read(tocSearchProvider.notifier).start(query);
    _searchSession.startTextSearch(
      query,
      caseInsensitive: true,
      goToFirstMatch: false,
      searchImmediately: true,
      startPageNumber: _currentPage,
      maxResults: 500,
    );
  }

  void _cancelSearch() {
    if (!_searchSession.isSearching) return;
    _searchCancelledByUser = true;
    _searchSyncTimer?.cancel();
    _searchStopwatch?.stop();
    _searchSession.stopTextSearch();
    _searchStatus.value = PdfSearchUiStatus.cancelled;
    _syncSearchResultsToProvider();
  }

  void _clearSearch() {
    _searchCancelledByUser = false;
    _searchErrorMessage = null;
    _firstSearchMatchMs = null;
    _searchStopwatch?.stop();
    _searchStopwatch = null;
    _searchSyncTimer?.cancel();
    _searchSession.resetTextSearch();
    _searchStatus.value = PdfSearchUiStatus.idle;
    ref.read(tocSearchProvider.notifier).clear();
  }

  void _onSearchSessionChanged() {
    if (_searchCancelledByUser) return;
    if (_firstSearchMatchMs == null && _searchSession.matches.isNotEmpty) {
      _firstSearchMatchMs = _searchStopwatch?.elapsedMilliseconds;
    }
    _searchSyncTimer?.cancel();
    if (!_searchSession.isSearching) {
      _syncSearchResultsToProvider();
      return;
    }
    _searchSyncTimer = Timer(
      const Duration(milliseconds: 120),
      _syncSearchResultsToProvider,
    );
  }

  void _syncSearchResultsToProvider() {
    if (!mounted || _exitCommitScheduled) return;
    final query = ref.read(tocSearchProvider).query;
    if (query == null || query.isEmpty) return;

    final matches = _searchSession.matches;
    final grouped = <int, List<SearchResultSubitemModel>>{};

    for (final match in matches) {
      final relStart =
          (match.start - match.contextStart).clamp(0, match.contextText.length);
      final relEnd = (match.end - match.contextStart)
          .clamp(relStart, match.contextText.length);

      final pre =
          match.contextText.substring(0, relStart).replaceAll('\n', ' ');
      final matched =
          match.contextText.substring(relStart, relEnd).replaceAll('\n', ' ');
      final post = match.contextText.substring(relEnd).replaceAll('\n', ' ');

      final base = _searchSession.ocrStart(match.pageNumber, match.start);
      grouped.putIfAbsent(match.pageNumber, () => []).add(
            SearchResultSubitemModel(
              cfi: base != null && match.start >= base
                  ? PdfLocator.encodeOcrAnchor(
                      match.pageNumber, match.start - base, match.end - base,
                      partial: base > 0)
                  : PdfLocator.encodeSelectionAnchor(
                      startPage: match.pageNumber,
                      startOffset: match.start,
                      endOffset: match.end,
                    ),
              pre: pre,
              match: matched,
              post: post,
            ),
          );
    }

    final pageNumbers = grouped.keys.toList()..sort();
    final models = <SearchResultModel>[
      for (final pageNum in pageNumbers)
        SearchResultModel(
          label: 'Page $pageNum',
          cfi: PdfLocator.encodePageCfi(pageNum),
          subitems: grouped[pageNum]!,
        ),
    ];

    final notifier = ref.read(tocSearchProvider.notifier);
    notifier.start(query);
    for (final model in models) {
      notifier.addResult(model);
    }

    // Do NOT force progress to 1.0 when search stopped prematurely (limit
    // reached, cancelled, or error); report exact upstream completion status.
    final double progress;
    final PdfSearchUiStatus nextStatus;
    String? errorMsg;

    if (_searchCancelledByUser) {
      progress = (_searchSession.searchProgress ?? 0.0).clamp(0.0, 0.99);
      nextStatus = PdfSearchUiStatus.cancelled;
    } else if (_searchSession.searchError != null) {
      progress = (_searchSession.searchProgress ?? 0.0).clamp(0.0, 0.99);
      nextStatus = PdfSearchUiStatus.error;
      errorMsg = _searchSession.searchError.toString();
    } else if (_searchSession.isSearching) {
      progress = (_searchSession.searchProgress ?? 0.0).clamp(0.0, 0.99);
      nextStatus = PdfSearchUiStatus.searching;
    } else if (_searchSession.isResultLimitReached) {
      progress = (_searchSession.searchProgress ?? 0.0).clamp(0.0, 0.99);
      nextStatus = PdfSearchUiStatus.resultLimitReached;
    } else if (_searchSession.isSearchComplete) {
      progress = 1.0;
      if (matches.isNotEmpty) {
        nextStatus = PdfSearchUiStatus.completedWithMatches;
      } else if (_searchSession.confirmedNoTextLayer) {
        // Only report noTextLayer when EVERY page in the document was scanned
        // during this search and confirmed empty (prevents false positives on
        // hybrid PDFs with scanned covers and selectable interior pages).
        nextStatus = PdfSearchUiStatus.noTextLayer;
      } else {
        nextStatus = PdfSearchUiStatus.noMatches;
      }
    } else {
      progress = (_searchSession.searchProgress ?? 0.0).clamp(0.0, 0.99);
      nextStatus = matches.isNotEmpty
          ? PdfSearchUiStatus.completedWithMatches
          : PdfSearchUiStatus.noMatches;
    }

    notifier.updateProgress(progress);

    if (!_searchSession.isSearching && _searchStopwatch?.isRunning == true) {
      _searchStopwatch!.stop();
      AnxLog.info(
        'PdfSearch completed: status=$nextStatus, matches=${matches.length}, '
        'firstMatchMs=$_firstSearchMatchMs, totalMs=${_searchStopwatch!.elapsedMilliseconds}',
      );
    }

    _searchErrorMessage = errorMsg;
    _searchStatus.value = nextStatus;
  }

  // ==================== Bookmarks ====================

  BookmarkModel? _findCurrentPageBookmark(List<BookmarkModel> bookmarks) {
    for (final bm in bookmarks) {
      final page = PdfLocator.extractPageNumber(bm.cfi, maxPage: _totalPages);
      if (page == _currentPage) return bm;
    }
    return null;
  }

  Future<void> _toggleCurrentPageBookmark(List<BookmarkModel> bookmarks) async {
    if (!_isDocumentReady || _totalPages <= 0) return;
    final existing = _findCurrentPageBookmark(bookmarks);
    if (existing != null && existing.id != null) {
      ref
          .read(BookmarkProvider(_book.id).notifier)
          .removeBookmark(id: existing.id);
      return;
    }

    String snippet = 'Page $_currentPage';
    final page = _currentPage;
    final cleaned = (await _pageText(page)).replaceAll(RegExp(r'\s+'), ' ').trim();
    if (!mounted || page != _currentPage) return;
    if (cleaned.isNotEmpty) {
      snippet = cleaned.length > 80 ? '${cleaned.substring(0, 80)}…' : cleaned;
    }

    final now = DateTime.now();
    await ref.read(BookmarkProvider(_book.id).notifier).addBookmark(
          BookmarkModel(
            bookId: _book.id,
            content: snippet,
            cfi: PdfLocator.encodePageCfi(_currentPage),
            chapter: chapterTitle,
            percentage: _percentage,
            createTime: now,
            updateTime: now,
          ),
        );
  }

  // ==================== Password Dialog ====================

  Future<String?> _requestPassword() async {
    if (!mounted ||
        _exitCommitScheduled ||
        ModalRoute.isCurrentOf(context) != true) {
      return null;
    }
    final password = await requestPdfPassword(context);
    if (password == null) {
      _progressGuard.onPasswordCancelled();
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_exitCommitScheduled &&
              ModalRoute.isCurrentOf(context) == true) {
            Navigator.of(context).pop();
          }
        });
      }
    }
    return password;
  }

  // ==================== Tap & Keyboard Arbitration ====================

  bool _onGeneralTap(
    BuildContext context,
    PdfViewerController controller,
    PdfViewerGeneralTapHandlerDetails details,
  ) {
    if (_drawerOpen) return true;
    _resetAwakeTimer();

    if (_tappedNote != null) {
      setState(() {
        _tappedNote = null;
        _tappedNoteAnchor = null;
        _tappedNoteBottomY = null;
      });
      return true;
    }

    if (controller.isReady &&
        details.tapOn == PdfViewerPart.background &&
        (details.type == PdfViewerGeneralTapType.longPress ||
            details.type == PdfViewerGeneralTapType.secondaryTap)) {
      final layouts = controller.layout.pageLayouts;
      final point = details.documentPosition;
      final index = layouts.indexWhere((rect) => rect.contains(point));
      if (index >= 0) {
        final page = layouts[index];
        unawaited(_openOcr(
          pageNumber: index + 1,
          point: (point - page.topLeft).scale(1 / page.width, 1 / page.height),
        ));
        return true;
      }
    }

    if (details.type == PdfViewerGeneralTapType.doubleTap) {
      if (details.tapOn == PdfViewerPart.selectedText || !controller.isReady) {
        return false;
      }
      final targetZoom = PdfZoomHelper.resolveDoubleTapZoom(
        currentZoom: controller.currentZoom,
        baselineZoom: _baselineZoomForCurrentPage(),
      );
      _cropApplyToken++;
      if (_cropEnabled &&
          controller.currentZoom > _baselineZoomForCurrentPage() + .15) {
        _resetZoom();
      } else {
        unawaited(controller.setZoom(details.documentPosition, targetZoom,
            duration: _navigationDuration));
      }
      setState(() {});
      return true;
    }

    if (details.type != PdfViewerGeneralTapType.tap) {
      return false;
    }

    if (details.tapOn == PdfViewerPart.selectedText) {
      return false;
    }

    // If a text selection is active, tap clears selection first rather than
    // turning pages.
    if (controller.isReady &&
        controller.textSelectionDelegate.hasSelectedText) {
      _clearTextSelection();
      return true;
    }

    final outerTapPos = _pdfViewerToOuterPoint(details.localPosition);

    // Check if the user tapped on an existing persistent highlight/underline
    // or scanned-PDF area highlight.
    if (controller.isReady && _document != null) {
      final hit = _hitTestAnnotationAt(details.documentPosition);
      if (hit != null) {
        final anchorBounds = _computeOuterBoundsForNote(hit.note);
        setState(() {
          _tappedNote = hit.note;
          _tappedNoteAnchor = anchorBounds?.topCenter ?? outerTapPos;
          _tappedNoteBottomY = anchorBounds?.bottom ?? (outerTapPos.dy + 16.0);
        });
        return true;
      }
    }

    // Apply Anx tap zones (respecting zoom state to avoid accidental page turns).
    final renderBox =
        _viewerKey.currentContext?.findRenderObject() as RenderBox?;
    final size = renderBox?.size ?? MediaQuery.sizeOf(context);
    if (size.width <= 0 || size.height <= 0) return false;

    final normX = (outerTapPos.dx / size.width).clamp(0.0, 1.0);
    final normY = (outerTapPos.dy / size.height).clamp(0.0, 1.0);
    final action = _resolveTapZoneAction(normX, normY);

    final isZoomedIn = controller.isReady &&
        controller.currentZoom > (_baselineZoomForCurrentPage() + 0.15);

    switch (action) {
      case PageTurningType.menu:
        _toggleChrome(_chromeHidden);
        return true;
      case PageTurningType.prev:
        if (!isZoomedIn) {
          _prevPage();
          return true;
        }
        return false;
      case PageTurningType.next:
        if (!isZoomedIn) {
          _nextPage();
          return true;
        }
        return false;
      case PageTurningType.none:
        return false;
    }
  }

  Offset _outerToPdfViewerPoint(Offset outerLocal) {
    final outerBox =
        _viewerKey.currentContext?.findRenderObject() as RenderBox?;
    final innerBox =
        _pdfViewerInnerKey.currentContext?.findRenderObject() as RenderBox?;
    if (outerBox == null ||
        innerBox == null ||
        !outerBox.attached ||
        !innerBox.attached) {
      return outerLocal;
    }
    return innerBox.globalToLocal(outerBox.localToGlobal(outerLocal));
  }

  Offset _pdfViewerToOuterPoint(Offset pdfLocal) {
    final outerBox =
        _viewerKey.currentContext?.findRenderObject() as RenderBox?;
    final innerBox =
        _pdfViewerInnerKey.currentContext?.findRenderObject() as RenderBox?;
    if (outerBox == null ||
        innerBox == null ||
        !outerBox.attached ||
        !innerBox.attached) {
      return pdfLocal;
    }
    return outerBox.globalToLocal(innerBox.localToGlobal(pdfLocal));
  }

  Rect? _computeOuterBoundsForNote(BookNote note) {
    if (!_pdfController.isReady) return null;
    final region = PdfLocator.decodeRegionAnchor(
      note.cfi,
      maxPage: _totalPages > 0 ? _totalPages : null,
    );
    if (region != null) {
      final pageLayouts = _pdfController.layout.pageLayouts;
      final idx = region.pageNumber - 1;
      if (idx >= 0 && idx < pageLayouts.length) {
        final pageRect = pageLayouts[idx];
        final docRect = Rect.fromLTRB(
          pageRect.left + region.left * pageRect.width,
          pageRect.top + region.top * pageRect.height,
          pageRect.left + region.right * pageRect.width,
          pageRect.top + region.bottom * pageRect.height,
        );
        final corners = [
          _pdfViewerToOuterPoint(
              _pdfController.documentToLocal(docRect.topLeft)),
          _pdfViewerToOuterPoint(
              _pdfController.documentToLocal(docRect.topRight)),
          _pdfViewerToOuterPoint(
              _pdfController.documentToLocal(docRect.bottomLeft)),
          _pdfViewerToOuterPoint(
              _pdfController.documentToLocal(docRect.bottomRight)),
        ];
        final left = corners.map((c) => c.dx).reduce(math.min);
        final top = corners.map((c) => c.dy).reduce(math.min);
        final right = corners.map((c) => c.dx).reduce(math.max);
        final bottom = corners.map((c) => c.dy).reduce(math.max);
        return Rect.fromLTRB(left, top, right, bottom);
      }
    }
    return null;
  }

  ResolvedPdfAnnotation? _hitTestAnnotationAt(Offset documentPosition) {
    final doc = _document;
    if (doc == null || !_pdfController.isReady) return null;
    final pageLayouts = _pdfController.layout.pageLayouts;
    for (int i = 0; i < pageLayouts.length && i < doc.pages.length; i++) {
      final rect = pageLayouts[i];
      if (!rect.contains(documentPosition)) continue;
      final page = doc.pages[i];
      final localInPage = documentPosition - rect.topLeft;
      final normalizedPoint = rect.width > 0 && rect.height > 0
          ? Offset(
              (localInPage.dx / rect.width).clamp(0.0, 1.0),
              (localInPage.dy / rect.height).clamp(0.0, 1.0),
            )
          : null;
      final pdfPoint = localInPage.toPdfPoint(
        page: page,
        scaledPageSize: rect.size,
      );
      return _annotationManager.hitTest(
        page.pageNumber,
        pdfPoint,
        normalizedPagePoint: normalizedPoint,
      );
    }
    return null;
  }

  PageTurningType _resolveTapZoneAction(double x, double y) {
    final part = coordinatesToPart(x, y);
    PageTurningType action;
    final mode = PageTurnMode.fromCode(Prefs().pageTurnMode);
    if (mode == PageTurnMode.simple) {
      final typeIdx =
          Prefs().pageTurningType.clamp(0, pageTurningTypes.length - 1);
      action = pageTurningTypes[typeIdx][part];
      if (Prefs().swapPageTurnArea) {
        if (action == PageTurningType.prev) {
          action = PageTurningType.next;
        } else if (action == PageTurningType.next) {
          action = PageTurningType.prev;
        }
      }
    } else {
      final custom = Prefs().customPageTurnConfig;
      action = PageTurningType.values[custom[part]];
    }

    if (Prefs().keyboardShortcutTurnPage &&
        (action == PageTurningType.prev || action == PageTurningType.next)) {
      return PageTurningType.none;
    }
    return action;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (_drawerOpen || event is! KeyDownEvent || readerIsEditingText ||
        ModalRoute.isCurrentOf(context) != true) {
      return KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape &&
        _desktop.enabled(context)) {
      return KeyEventResult.ignored;
    }
    final action = PdfKeyboardHandler.resolveKeyDown(
      logicalKey: event.logicalKey,
      physicalKey: event.physicalKey,
      isControlOrMetaPressed: HardwareKeyboard.instance.isControlPressed ||
          HardwareKeyboard.instance.isMetaPressed,
      isAltPressed: HardwareKeyboard.instance.isAltPressed,
      chromeHidden: _chromeHidden,
      keyboardShortcutTurnPage: Prefs().keyboardShortcutTurnPage,
      volumeKeyTurnPage: Prefs().volumeKeyTurnPage,
      isRightToLeft: _pdfConfig.viewMode == PdfViewMode.facingPages &&
          _pdfConfig.readingDirection == PdfReadingDirection.rtl,
    );

    switch (action) {
      case PdfKeyboardAction.none:
        return KeyEventResult.ignored;
      case PdfKeyboardAction.nextPage:
        _nextPage();
        return KeyEventResult.handled;
      case PdfKeyboardAction.prevPage:
        _prevPage();
        return KeyEventResult.handled;
      case PdfKeyboardAction.firstPage:
        if (_isDocumentReady) unawaited(_goToPageInternal(1));
        return KeyEventResult.handled;
      case PdfKeyboardAction.lastPage:
        if (_isDocumentReady && _totalPages > 0) {
          unawaited(_goToPageInternal(_totalPages));
        }
        return KeyEventResult.handled;
      case PdfKeyboardAction.toggleChrome:
        _toggleChrome(_chromeHidden);
        return KeyEventResult.handled;
      case PdfKeyboardAction.dismissOverlay:
        return _dismissOverlay()
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      case PdfKeyboardAction.openSearch:
        if (!_isDocumentReady) return KeyEventResult.ignored;
        _openDrawer(search: true);
        return KeyEventResult.handled;
      case PdfKeyboardAction.openJumpToPage:
        if (!_isDocumentReady || _totalPages <= 0) {
          return KeyEventResult.ignored;
        }
        unawaited(_openJumpToPageDialog());
        return KeyEventResult.handled;
      case PdfKeyboardAction.zoomIn:
        _zoomBy(1.2);
        return KeyEventResult.handled;
      case PdfKeyboardAction.zoomOut:
        _zoomBy(1 / 1.2);
        return KeyEventResult.handled;
      case PdfKeyboardAction.resetZoom:
        _resetZoom();
        return KeyEventResult.handled;
      case PdfKeyboardAction.rotateClockwise:
        _rotateClockwise();
        return KeyEventResult.handled;
      case PdfKeyboardAction.historyBack:
        unawaited(_goBackHistory());
        return KeyEventResult.handled;
      case PdfKeyboardAction.historyForward:
        unawaited(_goForwardHistory());
        return KeyEventResult.handled;
    }
  }

  Future<void> _openJumpToPageDialog() async {
    final target = await showPdfJumpToPageDialog(
      context,
      currentPage: _currentPage,
      totalPages: _totalPages,
    );
    if (target != null && mounted) {
      await _goToPageInternal(target);
    }
  }

  void _updatePdfConfig(PdfConfig next) {
    final cropChanged = next.marginCropMode != _pdfConfig.marginCropMode ||
        next.useOddEvenCrop != _pdfConfig.useOddEvenCrop ||
        (next.marginCropMode == PdfMarginCropMode.manual &&
            (next.manualCropPercent != _pdfConfig.manualCropPercent ||
                next.rightCropPercent != _pdfConfig.rightCropPercent));
    final layoutChanged = next.viewMode != _pdfConfig.viewMode ||
        next.rotationQuarterTurns != _pdfConfig.rotationQuarterTurns;
    Prefs().savePdfConfigForBook(_book.id, next);
    setState(() => _pdfConfig = next);
    if ((layoutChanged && next.marginCropMode != PdfMarginCropMode.off) ||
        cropChanged) {
      _scheduleCrop();
    }
  }

  void _rotateClockwise() {
    if (!_isDocumentReady) return;
    _updatePdfConfig(
      _pdfConfig.copyWith(
        rotationQuarterTurns: (_pdfConfig.rotationQuarterTurns + 1) % 4,
      ),
    );
  }

  // ==================== Chrome, Panels & AI Chat ====================

  bool get _hasOverlay =>
      _desktop.open ||
      !_chromeHidden ||
      _isRegionCaptureActive ||
      _ocrSelection != null ||
      _tappedNote != null ||
      _isReflowMode ||
      _hasSelection ||
      _splitOpen;

  bool get _hasLiveSelection => _pdfController.isReady &&
      _pdfController.textSelectionDelegate.hasSelectedText;

  void _syncSelection() {
    if (!mounted || _exitCommitScheduled) return;
    final selected = _hasLiveSelection;
    if (_hasSelection != selected) setState(() => _hasSelection = selected);
  }

  void _clearTextSelection() {
    // The viewer's selection notification is debounced. A reader can
    // already be replying in the side panel when the next Back arrives.
    unawaited(_pdfController.textSelectionDelegate
        .clearTextSelection()
        .then((_) => _syncSelection()));
  }

  bool _dismissOverlay() {
    if (_drawerOpen) {
      _scaffoldKey.currentState?.closeDrawer();
    } else if (_selectionResults.dismiss()) {
      return true;
    } else if (_activePanel != _PdfBottomPanelType.none) {
      _togglePanel(_activePanel);
    } else if (!_chromeHidden) {
      _toggleChrome(false);
    } else if (_isRegionCaptureActive) {
      setState(() => _isRegionCaptureActive = false);
    } else if (_ocrSelection != null) {
      setState(() => _ocrSelection = null);
    } else if (_tappedNote != null) {
      setState(() {
        _tappedNote = null;
        _tappedNoteAnchor = null;
        _tappedNoteBottomY = null;
      });
    } else if (_desktop.open && !_hasLiveSelection) {
      _desktop.dismiss();
    } else if (_isReflowMode) {
      if (_splitOpen) {
        _closeSplit();
      } else {
        setState(() => _isReflowMode = false);
      }
    } else if (_hasLiveSelection) {
      _clearTextSelection();
    } else if (_splitOpen) {
      _closeSplit();
    } else {
      return false;
    }
    _overlayRequest++;
    return true;
  }

  void _toggleChrome(bool show) {
    _overlayRequest++;
    setState(() {
      _chromeHidden = !show;
      if (!show) {
        _activePanel = _PdfBottomPanelType.none;
        if (Prefs().hideStatusBar) {
          ReaderSystemBars.chrome(this, visible: false);
        }
        _readerFocusNode.requestFocus();
      } else {
        ReaderSystemBars.chrome(this, visible: true);
        _readerFocusNode.unfocus();
      }
    });
  }

  Future<void> _showReflowOriginalPage() async {
    final request = ++_overlayRequest;
    final bytes = await _captureCurrentPagePng();
    if (!mounted ||
        !_isReflowMode ||
        request != _overlayRequest ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    if (bytes == null) {
      AnxToast.show(L10n.of(context).pdfReflowOriginalUnavailable);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(L10n.of(context).pdfReflowCompareOriginal),
            ),
            Flexible(
              child: InteractiveViewer(
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(MaterialLocalizations.of(context).closeButtonLabel),
            ),
          ],
        ),
      ),
    );
  }

  Future<Uint8List?> _captureCurrentPagePng() async {
    final doc = _document;
    final capturedPage = _currentPage;
    if (doc == null || _currentPage < 1 || _currentPage > doc.pages.length) {
      return null;
    }
    try {
      final page = doc.pages[_currentPage - 1];
      const maxDim = 1280.0;
      final scale = math.min(
        2.0,
        maxDim / math.max(page.width, page.height),
      );
      final outW = math.max(1, (page.width * scale).round());
      final outH = math.max(1, (page.height * scale).round());
      final rendered = await page.renderForDisplay(
        width: outW,
        height: outH,
        fullWidth: outW.toDouble(),
        fullHeight: outH.toDouble(),
      );
      if (rendered == null) return null;
      try {
        final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
        if (!mounted ||
            _exitCommitScheduled ||
            bytes == null ||
            capturedPage != _currentPage) {
          return null;
        }
        return Uint8List.sublistView(bytes);
      } finally {
        rendered.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  Future<void> _findInBook() async {
    final quote = await showBookLookup(context, _book, onOpen: _openBookSource);
    if (mounted && quote != null) _showAiChat(quoteContext: quote);
  }

  Future<void> _openBookSource(BookPassage passage) async {
    _toggleChrome(false);
    final fromReflow = _isReflowMode;
    final found = await _jumpToSelectionLocation(
      passage.locator,
      recordHistory: true,
      passageText: passage.text,
      promoteReading: true,
    );
    if (mounted && found && _desktop.open) _desktop.openSource();
    // Keep the reflowed text and scroll position until a source is verified.
    if (mounted && found && fromReflow && _isReflowMode) {
      setState(() => _isReflowMode = false);
    }
  }

  List<Widget> _buildPdfAiChatTrailing(BuildContext context) {
    final isRight = Prefs().aiPanelPosition == AiPanelPositionEnum.right;
    return [
      IconButton(
        onPressed: () {
          setState(() {
            Prefs().aiPanelPosition = isRight
                ? AiPanelPositionEnum.bottom
                : AiPanelPositionEnum.right;
            _showAiChat();
          });
        },
        icon: Icon(isRight ? Icons.arrow_downward : Icons.arrow_forward),
        tooltip: isRight
            ? L10n.of(context).aiShowAtBottom
            : L10n.of(context).aiShowAtRight,
      ),
      IconButton(
        icon: const Icon(Icons.close),
        onPressed: _closeSplit,
      ),
    ];
  }

  void _showAiChat({
    String? content,
    Uint8List? imageBytes,
    AiReadingQuoteContext? quoteContext,
  }) {
    final effectiveQuote = quoteContext ??
        (((content != null && content.trim().isNotEmpty) ||
                (imageBytes != null && imageBytes.isNotEmpty))
            ? AiReadingQuoteContext(
                selectedText: content,
                imageBytes: imageBytes,
                bookId: _book.id,
                bookTitle: _book.title,
                chapterTitle: chapterTitle,
                pageNumber: _currentPage,
                cfi: PdfLocator.encodePageCfi(_currentPage),
              )
            : null);

    final split = _desktop.splitChat(context);
    if (_desktop.enabled(context) && split) {
      _desktop.showChat(AiChatStream(
        bookId: _book.id,
        bookTitle: _book.title,
        key: _aiChatKey,
        readerBook: _book,
        onOpenPassage: _openBookSource,
        initialQuoteContext: effectiveQuote,
        initialImageBytes: effectiveQuote == null ? imageBytes : null,
        sendImmediate: false,
        onCaptureCurrentPage: _captureCurrentPagePng,
      ));
      if (effectiveQuote != null && !effectiveQuote.isEmpty) {
        _aiChatKey.currentState?.setQuoteContext(effectiveQuote);
      }
      return;
    }
    if (!split) {
      if (_aiChat != null) {
        _split.value = 0;
        setState(() => _aiChat = null);
      }
      showReaderSheet(
        context: context,
        sheetAnimationStyle: _reduceMotion ? AnimationStyle.noAnimation : null,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        useSafeArea: true,
        enableDrag: false,
        builder: (ctx) => Material(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          clipBehavior: Clip.antiAlias,
          child: ReaderPanel(
              avoidKeyboard: false,
              child: AiChatStream(
                bookId: _book.id,
                bookTitle: _book.title,
                key: _desktop.hasChat ? null : _aiChatKey,
                readerBook: _book,
                onOpenPassage: (passage) {
                  Navigator.pop(ctx);
                  _openBookSource(passage);
                },
                initialQuoteContext: effectiveQuote,
                initialImageBytes: effectiveQuote == null ? imageBytes : null,
                sendImmediate: false,
                onCaptureCurrentPage: _captureCurrentPagePng,
              )),
        ),
      );
      return;
    }

    setState(() {
      _aiChat = AiChatStream(
        bookId: _book.id,
        bookTitle: _book.title,
        key: _aiChatKey,
        readerBook: _book,
        onOpenPassage: (passage) {
          _closeSplit();
          _openBookSource(passage);
        },
        initialQuoteContext: effectiveQuote,
        initialImageBytes: effectiveQuote == null ? imageBytes : null,
        sendImmediate: false,
        onCaptureCurrentPage: _captureCurrentPagePng,
        trailing: _buildPdfAiChatTrailing(context),
      );
    });
    if (_reduceMotion) {
      _split.value = 1;
    } else {
      _split.forward();
    }
    if (effectiveQuote != null && !effectiveQuote.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _aiChatKey.currentState?.setQuoteContext(effectiveQuote);
      });
    }
  }

  // ==================== Zoom & Layout Helpers ====================

  PdfPageLayoutStrategy _buildLayoutStrategy() {
    switch (_pdfConfig.viewMode) {
      case PdfViewMode.verticalScroll:
        return const SequentialPagesLayout(
          scrollDirection: Axis.vertical,
          fitMode: PdfFitMode.fill,
        );
      case PdfViewMode.horizontalScroll:
        return const SequentialPagesLayout(
          scrollDirection: Axis.horizontal,
          fitMode: PdfFitMode.fit,
        );
      case PdfViewMode.facingPages:
        return FacingPagesLayout(
          coverPage: _pdfConfig.coverPageSeparate,
          rightToLeft: _pdfConfig.readingDirection == PdfReadingDirection.rtl,
          fitMode: PdfFitMode.fit,
        );
    }
  }

  PanAxis _buildPanAxis() {
    if (_pdfConfig.viewMode == PdfViewMode.verticalScroll &&
        _pdfConfig.horizontalScrollLock) {
      return PanAxis.vertical;
    }
    return PanAxis.free;
  }

  bool get _cropEnabled =>
      _pdfConfig.marginCropMode != PdfMarginCropMode.off &&
      _pdfConfig.viewMode != PdfViewMode.facingPages;

  void _scheduleCrop() {
    final token = ++_cropApplyToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || token != _cropApplyToken || !_pdfController.isReady) {
        return;
      }
      unawaited(_applyMarginCropForPage(_currentPage));
    });
  }

  PdfCropTransform _cropTransform() {
    if (_cropEnabled && _pdfConfig.marginCropMode == PdfMarginCropMode.manual) {
      return PdfMarginCropper.computeManualCropTransform(
          _pdfConfig.manualCropPercent,
          rightMargin: _pdfConfig.rightCropPercent);
    }
    final bounds = _cropEnabled
        ? _cropCache.boundsForPage(_currentPage,
            useOddEven: _pdfConfig.useOddEvenCrop)
        : null;
    return PdfMarginCropper.computeAutoCropTransform(
        bounds ?? const Rect.fromLTWH(0, 0, 1, 1));
  }

  double _baselineZoomForCurrentPage() {
    if (!_pdfController.isReady) return _homeZoom;
    if (_pdfConfig.viewMode == PdfViewMode.facingPages ||
        (!_cropEnabled &&
            _pdfConfig.viewMode == PdfViewMode.horizontalScroll)) {
      return _pdfController.minScale;
    }
    final rect = _pdfController.layout.pageLayouts[_currentPage - 1];
    if (rect.width <= 0) return _homeZoom;
    final width =
        _pdfController.viewSize.width - 2 * _pdfController.layout.margin;
    final zoom = width / rect.width * _cropTransform().zoomFactor;
    return zoom.clamp(_pdfController.minScale, _pdfController.maxScale);
  }

  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);
  Duration get _navigationDuration =>
      _reduceMotion ? Duration.zero : const Duration(milliseconds: 200);

  PdfPaging? _buildPaging() {
    switch (_pdfConfig.viewMode) {
      case PdfViewMode.verticalScroll:
        return null;
      case PdfViewMode.horizontalScroll:
      case PdfViewMode.facingPages:
        return _reduceMotion
            ? const PdfPaging(duration: Duration.zero)
            : const PdfPaging();
    }
  }

  void _zoomBy(double factor) {
    if (!_pdfController.isReady) return;
    _cropApplyToken++;
    final next = PdfZoomHelper.clampZoom(_pdfController.currentZoom * factor);
    _pdfController.setZoom(_pdfController.centerPosition, next,
        duration: _navigationDuration);
    setState(() {});
  }

  void _resetZoom() {
    unawaited(_applyMarginCropForPage(_currentPage));
  }

  Future<void> _applyMarginCropForPage(int pageNumber) async {
    final doc = _document;
    if (!_pdfController.isReady ||
        doc == null ||
        pageNumber < 1 ||
        pageNumber > doc.pages.length ||
        pageNumber != _currentPage) {
      return;
    }
    final token = ++_cropApplyToken;
    final idx = pageNumber - 1;
    // A prior page's odd/even union can widen the safe area but cannot tell us
    // whether an unseen page has marginal text. Always measure that page first.
    if (_cropEnabled &&
        _pdfConfig.marginCropMode == PdfMarginCropMode.auto &&
        _cropCache.boundsForPage(pageNumber, useOddEven: false) == null) {
      try {
        final page = await doc.pages[idx].ensureLoaded();
        if (!mounted || token != _cropApplyToken) return;
        final bounds = await PdfMarginCropper.probePageContentBounds(page);
        if (!mounted || token != _cropApplyToken) return;
        _cropCache.recordPageBounds(pageNumber, bounds);
      } catch (_) {
        if (!mounted || token != _cropApplyToken) return;
        _cropCache.recordPageBounds(
            pageNumber, const Rect.fromLTWH(0, 0, 1, 1));
      }
    }
    if (!_pdfController.isReady || pageNumber != _currentPage) return;
    final rect = _pdfController.layout.pageLayouts[idx];
    final center = _pdfController.centerPosition;
    final x = _pdfConfig.viewMode == PdfViewMode.facingPages
        ? center.dx
        : rect.left + rect.width * _cropTransform().centerXRatio;
    final zoom = _baselineZoomForCurrentPage();
    if ((_pdfController.currentZoom - zoom).abs() < .0001 &&
        (center.dx - x).abs() < .1) {
      return;
    }
    await _pdfController.setZoom(Offset(x, center.dy), zoom,
        duration: Duration.zero);
    if (mounted && !_chromeHidden && token == _cropApplyToken) setState(() {});
  }

  void _openThumbnailGrid(List<BookmarkModel> bookmarks) {
    final doc = _document;
    if (doc == null || !_isDocumentReady) return;
    final bookmarkedPages = <int>{};
    for (final bm in bookmarks) {
      final p = PdfLocator.extractPageNumber(bm.cfi, maxPage: _totalPages);
      if (p != null) bookmarkedPages.add(p);
    }
    _toggleChrome(false);
    showReaderSheet<void>(
      context: context,
      sheetAnimationStyle: _reduceMotion ? AnimationStyle.noAnimation : null,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.78,
        child: PdfThumbnailGridSheet(
          document: doc,
          currentPage: _currentPage,
          bookmarkedPages: bookmarkedPages,
          onSelectPage: (page) => _goToPageInternal(page),
        ),
      ),
    );
  }

  void _onOcrChanged() {
    final change = OcrStore.textChanges.value;
    if (!mounted ||
        _exitCommitScheduled ||
        change == null ||
        _ocr?.store.ownsChange(change.id) != true) return;
    if (change.page case final page?) {
      // A deleted page will return no data. Do not rescan the document
      // while a batch of saved or synced corrections is arriving.
      _ocrFiles?.add(page);
    } else {
      _ocrFiles = null;
    }
    if (change.page == null || change.page == _currentPage) {
      // Discard prefetched audio as well as the stale sentence cursor.
      unawaited(TtsHandler().close(this));
      _ttsAdapter.stop();
      setState(() {
        _ocrSelection = null;
        _ocrRevision++;
      });
    }
    // A batch can change many pages in succession. Restart one active search
    // once the stream of updates settles, preserving explicit cancellation.
    _ocrRefresh?.cancel();
    _ocrRefresh = Timer(const Duration(milliseconds: 350), () {
      if (!mounted || _exitCommitScheduled || _searchCancelledByUser) return;
      final query = ref.read(tocSearchProvider).query;
      if (_searchSession.pattern != null && query != null && query.isNotEmpty) {
        _searchSession.resetTextSearch();
        _startSearch(query);
      }
    });
  }

  /// Browsing, searching and reading never start an OCR job.
  Future<OcrPage?> _savedOcr(int page) async {
    final doc = _document;
    if (doc == null) return null;
    try {
      final session = await _ocrSession(doc);
      if (session == null) return null;
      if (_ocrFiles == null) {
        final serial = OcrStore.textChanges.value?.serial;
        final pages = await session.store.availablePages();
        if (serial != OcrStore.textChanges.value?.serial) {
          return await session.store.readForReading(page);
        }
        _ocrFiles = pages;
      }
      return _ocrFiles!.contains(page)
          ? await session.store.readForReading(page)
          : null;
    } catch (_) {
      // A damaged record must not block reading the original text layer.
      return null;
    }
  }

  Future<String> _pageText(int page) async {
    final source = await _savedOcr(page);
    if (source != null && source.corrected && source.replaces('')) {
      return source.text;
    }
    final native =
        (await _annotationManager.loadPageStructuredText(page))?.fullText ?? '';
    return source != null && source.replaces(native) ? source.text : native;
  }

  Future<PdfOcrSession?> _ocrSession(PdfDocument doc) async {
    if (_ocr != null) return _ocr;
    // Match the index to the bytes actually open, even if an old database
    // row still carries another edition's digest. Warm-up shares this cache.
    final hash = (await BookIndex.instance.fileKey(_book)).split(':').last;
    if (!mounted || _exitCommitScheduled) return null;
    final session = await PdfOcrSession.open(hash, doc, title: _book.title);
    if (!mounted || _exitCommitScheduled || _ocr != null) {
      session.dispose();
      return _ocr;
    }
    return _ocr = session;
  }

  Future<void> _openOcr({int? pageNumber, Offset? point}) async {
    final doc = _document;
    if (doc == null || !_isDocumentReady || _exitCommitScheduled) return;
    final page = pageNumber ?? _currentPage;
    final request = ++_overlayRequest;
    bool active() =>
        request == _overlayRequest &&
        ModalRoute.isCurrentOf(context) == true &&
        !_drawerOpen;
    try {
      final activeSession = await _ocrSession(doc);
      if (!mounted || activeSession == null || !active()) return;
      if (point != null) {
        final result = await activeSession.store.read(page);
        if (!mounted || !active()) return;
        if (result != null && result.lines.isNotEmpty) {
          final lines = PdfReflowFormatter.orderedOcrLines(
              result.lines, _pdfConfig.columnOrder);
          final selection = OcrSelection.hitTest(page, lines, point);
          if (selection != null) {
            _clearTextSelection();
            setState(() => _ocrSelection = selection);
            return;
          }
          if (result.lines.every((line) => !line.box.isEmpty)) return;
        }
        // Keep ordinary PDF text selection and blank margins unchanged.
        final native = await _annotationManager.loadPageStructuredText(page);
        if (!mounted ||
            !active() ||
            (native?.fullText.trim().isNotEmpty ?? false)) {
          return;
        }
      }
      _toggleChrome(false);
      await showReaderSheet<void>(
        context: context,
        sheetAnimationStyle: _reduceMotion ? AnimationStyle.noAnimation : null,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => PdfOcrSheet(
            session: activeSession,
            page: page,
            allowCopy: doc.permissions?.allowsCopying != false),
      );
    } catch (_) {
      if (mounted && active()) AnxToast.show(L10n.of(context).pdfOcrError);
    }
  }

  Widget _buildOcrSelection(OcrSelection selection) {
    void dismiss() {
      if (mounted) setState(() => _ocrSelection = null);
    }

    return Positioned.fill(
      child: ListenableBuilder(
        listenable: _pdfController,
        builder: (context, _) {
          if (!_pdfController.isReady) return const SizedBox.shrink();
          final page = _pdfController.layout.pageLayouts[selection.page - 1];
          return LayoutBuilder(builder: (context, constraints) {
            return PdfOcrSelectionOverlay(
              selection: selection,
              pageSize: page.size,
              toScreen: (point) => _pdfViewerToOuterPoint(
                _pdfController.documentToLocal(
                  page.topLeft + point.scale(page.width, page.height),
                ),
              ),
              toPage: (point) => (_pdfController.localToDocument(
                        _outerToPdfViewerPoint(point),
                      ) -
                      page.topLeft)
                  .scale(1 / page.width, 1 / page.height),
              onDismiss: dismiss,
              buildMenu: (text, box, screen) => PdfContextMenuOverlay(
                key: ValueKey((selection.start, selection.end)),
                results: _selectionResults,
                book: _book,
                chapterTitle: chapterTitle,
                selectedText: text,
                anchorCfi: PdfLocator.encodeRegionAnchor(
                  pageNumber: selection.page,
                  left: box.left,
                  top: box.top,
                  right: box.right,
                  bottom: box.bottom,
                ),
                anchorPoint: screen.topCenter,
                selectionBottomY: screen.bottom,
                viewportSize: constraints.biggest,
                allowCopy: _document?.permissions?.allowsCopying != false,
                isOcr: true,
                dismissOnBackgroundTap: false,
                onNoteSaved: (note) {
                  _annotationManager.upsertNote(note);
                  ref.invalidate(bookNotesControllerProvider(_book));
                },
                onNoteDeleted: (note) {
                  if (note.id != null)
                    _annotationManager.removeNoteById(note.id!);
                  ref.invalidate(bookNotesControllerProvider(_book));
                },
                onAskAi: (quote) => _showAiChat(
                  quoteContext: quote.copyWith(pageNumber: selection.page),
                ),
                onNarrateFromHere: (_) async {},
                onDismiss: dismiss,
              ),
            );
          });
        },
      ),
    );
  }

  void _openReflowMode() {
    if (!_isDocumentReady || _totalPages <= 0) return;
    _toggleChrome(false);
    setState(() => _isReflowMode = true);
  }

  Future<List<String>> _loadReflowParagraphs(int page) async {
    final doc = _document;
    if (doc == null || page < 1 || page > doc.pages.length) return const [];
    final cached = await _savedOcr(page);
    final pageText = cached != null && cached.corrected && cached.replaces('')
        ? null
        : await _annotationManager.loadPageStructuredText(page);
    if (cached != null && cached.replaces(pageText?.fullText ?? '')) {
      final source = doc.pages[page - 1];
      return PdfReflowFormatter.formatOcrPage(cached.lines,
          order: _pdfConfig.columnOrder,
          aspectRatio: source.width / source.height);
    }
    return PdfReflowFormatter.formatPdfPageText(
      pageText,
      pageWidth: doc.pages[page - 1].width,
      order: _pdfConfig.columnOrder,
    );
  }

  Future<void> _saveRegionNote({
    required String content,
    required String readerNote,
    required int pageNumber,
    required String color,
    PdfRegionAnchor? regionAnchor,
    Uint8List? imageBytes,
  }) async {
    final now = DateTime.now();
    final cfi = regionAnchor != null
        ? PdfLocator.encodeRegionAnchor(
            pageNumber: regionAnchor.pageNumber,
            left: regionAnchor.left,
            top: regionAnchor.top,
            right: regionAnchor.right,
            bottom: regionAnchor.bottom,
          )
        : PdfLocator.encodePageCfi(pageNumber);
    final note = BookNote(
      bookId: _book.id,
      content: content,
      cfi: cfi,
      chapter: chapterTitle,
      type: 'highlight',
      color: color,
      readerNote: readerNote.isEmpty ? null : readerNote,
      createTime: now,
      updateTime: now,
    );
    final insertedId = await bookNoteDao.save(note);
    note.id = insertedId;
    if (regionAnchor != null && imageBytes != null && imageBytes.isNotEmpty) {
      unawaited(
        PdfRegionThumbnailService.cacheThumbnailFromImageBytes(
          bookId: _book.id,
          region: regionAnchor,
          imageBytes: imageBytes,
        ),
      );
    }
    _annotationManager.upsertNote(note);
    ref.invalidate(bookNotesControllerProvider(_book));
  }

  /// Resolves an unrotated marquee [viewportRect] into a normalized page-space
  /// [PdfRegionAnchor] (`pdf-rect:v1:...`), handling zoom and rotation cleanly.
  PdfRegionAnchor? _resolveViewportRectToRegionAnchor(Rect viewportRect) {
    final doc = _document;
    if (doc == null || !_pdfController.isReady) return null;

    final docCorners = [
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.topLeft)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.topRight)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.bottomLeft)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.bottomRight)),
    ];
    final docRect = Rect.fromLTRB(
      docCorners.map((p) => p.dx).reduce(math.min),
      docCorners.map((p) => p.dy).reduce(math.min),
      docCorners.map((p) => p.dx).reduce(math.max),
      docCorners.map((p) => p.dy).reduce(math.max),
    );

    final pageLayouts = _pdfController.layout.pageLayouts;
    int? bestIdx;
    double bestArea = 0.0;
    Rect? bestIntersect;
    for (int i = 0; i < pageLayouts.length && i < doc.pages.length; i++) {
      final pageRect = pageLayouts[i];
      if (!pageRect.overlaps(docRect)) continue;
      final inter = pageRect.intersect(docRect);
      final area = math.max(0.0, inter.width) * math.max(0.0, inter.height);
      if (area > bestArea) {
        bestArea = area;
        bestIdx = i;
        bestIntersect = inter;
      }
    }
    if (bestIdx == null || bestIntersect == null) return null;
    final pageRect = pageLayouts[bestIdx];
    if (pageRect.width <= 0 || pageRect.height <= 0) return null;

    final left =
        ((bestIntersect.left - pageRect.left) / pageRect.width).clamp(0.0, 1.0);
    final top =
        ((bestIntersect.top - pageRect.top) / pageRect.height).clamp(0.0, 1.0);
    final right = ((bestIntersect.right - pageRect.left) / pageRect.width)
        .clamp(0.0, 1.0);
    final bottom = ((bestIntersect.bottom - pageRect.top) / pageRect.height)
        .clamp(0.0, 1.0);
    if ((right - left) < 0.008 || (bottom - top) < 0.008) return null;

    return PdfRegionAnchor(
      pageNumber: doc.pages[bestIdx].pageNumber,
      left: left,
      top: top,
      right: right,
      bottom: bottom,
    );
  }

  /// Renders a saved [PdfRegionAnchor] directly via PDFium as PNG bytes so
  /// tapping an existing scanned-PDF highlight can send its image to Vision AI.
  Future<Uint8List?> _renderRegionAnchorPng(PdfRegionAnchor region) async {
    final doc = _document;
    if (doc == null ||
        region.pageNumber < 1 ||
        region.pageNumber > doc.pages.length) {
      return null;
    }
    try {
      final page = doc.pages[region.pageNumber - 1];
      final safeW = page.width > 0 ? page.width : 595.0;
      final safeH = page.height > 0 ? page.height : 842.0;
      // Render at high-enough virtual full page scale so cropped region <= 1400px.
      final regionW = math.max(0.02, region.right - region.left);
      final regionH = math.max(0.02, region.bottom - region.top);
      final scale = math.min(
        3.0,
        math.min(1200.0 / (safeW * regionW), 1200.0 / (safeH * regionH)),
      );
      final fullW = safeW * scale;
      final fullH = safeH * scale;
      final cropX = (region.left * fullW).round().clamp(0, fullW.round() - 1);
      final cropY = (region.top * fullH).round().clamp(0, fullH.round() - 1);
      final cropW = (regionW * fullW).round().clamp(4, fullW.round() - cropX);
      final cropH = (regionH * fullH).round().clamp(4, fullH.round() - cropY);

      final rendered = await page.renderForDisplay(
        x: cropX,
        y: cropY,
        width: cropW,
        height: cropH,
        fullWidth: fullW,
        fullHeight: fullH,
        backgroundColor: 0xFFFFFFFF,
      );
      if (rendered == null) return null;
      try {
        final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
        if (!mounted || _exitCommitScheduled || bytes == null) return null;
        return Uint8List.sublistView(bytes);
      } finally {
        rendered.dispose();
      }
    } catch (e, s) {
      AnxLog.warning('PdfReadingPage: failed to render region PNG: $e', s);
      return null;
    }
  }

  /// Extracts any structured PDF text whose bounding box falls inside
  /// [viewportRect] (in local coordinates of the viewer RepaintBoundary).
  Future<String> _extractTextInViewportRect(Rect viewportRect) async {
    final doc = _document;
    if (doc == null || !_pdfController.isReady) return '';

    final docCorners = [
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.topLeft)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.topRight)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.bottomLeft)),
      _pdfController
          .localToDocument(_outerToPdfViewerPoint(viewportRect.bottomRight)),
    ];
    final docRect = Rect.fromLTRB(
      docCorners.map((p) => p.dx).reduce(math.min),
      docCorners.map((p) => p.dy).reduce(math.min),
      docCorners.map((p) => p.dx).reduce(math.max),
      docCorners.map((p) => p.dy).reduce(math.max),
    );
    final pageLayouts = _pdfController.layout.pageLayouts;
    final buf = StringBuffer();

    for (int i = 0; i < pageLayouts.length && i < doc.pages.length; i++) {
      final pageRect = pageLayouts[i];
      if (!pageRect.overlaps(docRect)) continue;
      final page = doc.pages[i];
      final pageText =
          await _annotationManager.loadPageStructuredText(page.pageNumber);
      if (pageText == null || pageText.fragments.isEmpty) continue;

      final pagePieces = <String>[];
      for (final frag in pageText.fragments) {
        final fragDocRect =
            frag.bounds.toRectInDocument(page: page, pageRect: pageRect);
        if (fragDocRect.overlaps(docRect)) {
          pagePieces.add(frag.text);
        }
      }
      final joined = pagePieces.join().trim();
      if (joined.isNotEmpty) {
        if (buf.isNotEmpty) buf.write('\n');
        buf.write(joined);
      }
    }
    return buf.toString();
  }

  // ==================== Link Handling ====================

  Future<void> _onLinkTap(PdfLink link) async {
    if (link.dest != null) {
      if (link.dest!.pageNumber > 0) {
        _progressGuard.onPageChanged(
          link.dest!.pageNumber,
          explicitUserAction: true,
        );
      }
      _pushHistory(_currentPage);
      await _pdfController.goToDest(link.dest, duration: _navigationDuration);
      return;
    }
    final url = link.url;
    if (url == null || !mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: _reduceMotion ? AnimationStyle.noAnimation : null,
      builder: (ctx) => AlertDialog(
        title: Text(L10n.of(ctx).readingPageOpenExternalLinkTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(L10n.of(ctx).readingPageOpenExternalLinkMessage),
            const SizedBox(height: 8),
            SelectableText(url.toString()),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(L10n.of(ctx).commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(L10n.of(ctx).readingPageOpenExternalLinkAction),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    }
  }

  // ==================== ActiveReaderBridge Implementation ====================

  Future<bool> _jumpToSelectionLocation(
    String location, {
    required bool recordHistory,
    bool promoteReading = false,
    String? passageText,
  }) async {
    if (!_pdfController.isReady || _totalPages <= 0) return false;

    final ocr = PdfLocator.decodeOcrAnchor(location, maxPage: _totalPages);
    if (ocr != null && passageText != null) {
      final source = await _savedOcr(ocr.page);
      final saved = ocr.partial ? source?.crop : source;
      final native = saved != null && !saved.corrected && !saved.partial
          ? await _annotationManager.loadPageStructuredText(ocr.page)
          : null;
      if (!mounted || !_pdfController.isReady) return false;
      final text = saved?.text ?? '';
      if (saved == null ||
          saved.partial != ocr.partial ||
          (!saved.partial && !saved.replaces(native?.fullText ?? '')) ||
          ocr.end > text.length ||
          text.substring(ocr.start, ocr.end) != passageText) {
        AnxToast.show(L10n.of(context).bookPassageUnavailable);
        return false;
      }
      final rects =
          ocrCharacterRects(saved, _pdfController.document.pages[ocr.page - 1])
              .getRange(ocr.start, ocr.end)
              .where((r) => r.isNotEmpty)
              .toSet()
              .toList();
      if (recordHistory && (ocr.page - _currentPage).abs() > 1)
        _pushHistory(_currentPage);
      if (rects.isEmpty) {
        await _pdfController.goToPage(
            pageNumber: ocr.page,
            duration: promoteReading ? Duration.zero : _navigationDuration);
      } else {
        await _pdfController.goToRectInsidePage(
            pageNumber: ocr.page,
            rect: rects.first,
            anchor: PdfPageAnchor.center,
            duration: promoteReading ? Duration.zero : _navigationDuration);
      }
      if (!mounted ||
          !_pdfController.isReady ||
          _pdfController.pageNumber != ocr.page) return false;
      _progressGuard.onPageChanged(ocr.page,
          explicitUserAction: recordHistory || promoteReading);
      if (promoteReading) {
        _progressGuard.promoteTarget(explicitlyRequested: true);
        _scheduleProgressSave();
      }
      if (rects.isNotEmpty) {
        _annotationManager.showPassage(PdfAnnotationResolution(
            status: PdfAnnotationResolveStatus.exact,
            pageNumber: ocr.page,
            rects: rects));
      }
      return true;
    }
    final resolution = await _annotationManager.resolveLocationForJump(
      location,
      expectedContent: passageText,
    );
    if (!mounted || !_pdfController.isReady) return false;

    if (resolution.isResolved && resolution.pageNumber != null) {
      if (recordHistory && (resolution.pageNumber! - _currentPage).abs() > 1) {
        _pushHistory(_currentPage);
      }
      await _pdfController.goToRectInsidePage(
        pageNumber: resolution.pageNumber!,
        rect: resolution.rects.first,
        anchor: PdfPageAnchor.center,
        // A visible page can be closed before an animated jump completes.
        // Resume in a single frame, without publishing intermediate pages.
        duration: promoteReading ? Duration.zero : _navigationDuration,
      );
      if (!mounted ||
          !_pdfController.isReady ||
          _pdfController.pageNumber != resolution.pageNumber) return false;
      _progressGuard.onPageChanged(
        resolution.pageNumber!,
        explicitUserAction: recordHistory || promoteReading,
      );
      if (promoteReading) {
        _progressGuard.promoteTarget(explicitlyRequested: true);
        _scheduleProgressSave();
      }
      if (passageText != null) {
        _annotationManager.showPassage(resolution);
      }
      return true;
    }

    if (passageText != null) {
      // A stale citation must not move an ordinary (already writable) reader.
      AnxToast.show(L10n.of(context).bookPassageUnavailable);
      return false;
    }
    // Fallback: jump to start page if known, and clearly notify the user that
    // exact annotation grounding failed (while preserving the note record).
    final fallbackPage = resolution.pageNumber ??
        PdfLocator.extractPageNumber(location, maxPage: _totalPages);
    if (fallbackPage != null) {
      await _goToPageInternal(
        fallbackPage,
        recordHistory: recordHistory,
        explicitUserAction: recordHistory,
      );
    }
    if (mounted) {
      final l10n = L10n.of(context);
      final message = switch (resolution.status) {
        PdfAnnotationResolveStatus.ambiguous => l10n.pdfAnnotationAmbiguous,
        PdfAnnotationResolveStatus.unsupportedCrossPage =>
          l10n.pdfAnnotationCrossPageUnsupported,
        PdfAnnotationResolveStatus.noTextLayer => l10n.pdfAnnotationNoTextLayer,
        _ => l10n.pdfAnnotationNotFound,
      };
      AnxToast.show(message);
    }
    return false;
  }

  @override
  void goToLocation(String location) {
    if (!_pdfController.isReady || _totalPages <= 0) return;
    final anchor = PdfLocator.decodeSelectionAnchor(
      location,
      maxPage: _totalPages,
    );
    final region = PdfLocator.decodeRegionAnchor(
      location,
      maxPage: _totalPages,
    );
    if (anchor != null || region != null) {
      if (_desktop.open) _desktop.openSource();
      unawaited(_jumpToSelectionLocation(location, recordHistory: true));
      return;
    }
    final page = PdfLocator.extractPageNumber(location, maxPage: _totalPages);
    if (page != null) {
      if (_desktop.open) _desktop.openSource();
      unawaited(_goToPageInternal(page));
    }
  }

  @override
  void removeAnnotation(String location, {Object? id, String? type}) {
    _annotationManager.removeNoteByCfi(location);
  }

  @override
  Future<void> initTts({String? fromLocation}) async {
    final first = await _ttsAdapter.init(fromLocation: fromLocation);
    if (first.isEmpty && mounted) {
      AnxToast.show(L10n.of(context).pdfTtsNoTextLayer);
    }
  }

  @override
  void ttsStop() => _ttsAdapter.stop();

  @override
  Future<String> ttsPrepare() => _ttsAdapter.prepare();

  @override
  Future<String> ttsNext() => _ttsAdapter.next();

  @override
  Future<String> ttsPrev() => _ttsAdapter.prev();

  @override
  Future<String> ttsPrevSection() => _ttsAdapter.prevSection();

  @override
  Future<String> ttsNextSection() => _ttsAdapter.nextSection();

  @override
  Future<List<TtsSentence>> ttsCollectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) =>
      _ttsAdapter.collectDetails(
        count: count,
        includeCurrent: includeCurrent,
        offset: offset,
      );

  @override
  Future<void> ttsHighlightByLocation(String location) =>
      _ttsAdapter.highlightByLocation(location);

  Future<void> _startTts({String? fromLocation}) {
    return TtsHandler().open(
        Narration(
          owner: this,
          book: book,
          chapter: () => chapterTitle,
          locate: () => _ttsAdapter.init(fromLocation: fromLocation),
          next: _ttsAdapter.next,
          previous: _ttsAdapter.prev,
          collect: (count) =>
              _ttsAdapter.collectDetails(count: count, includeCurrent: true),
          highlight: _ttsAdapter.highlightByLocation,
          clear: _ttsAdapter.stop,
        ),
        restart: true);
  }

  // ==================== Build ====================

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final bookmarksAsync = ref.watch(BookmarkProvider(_book.id));
    final bookmarks = bookmarksAsync.valueOrNull ?? const <BookmarkModel>[];
    final currentBookmarkExists = _findCurrentPageBookmark(bookmarks) != null;

    final readTheme = Prefs().effectiveReadTheme(
        Theme.of(context).brightness == Brightness.dark, widget.initialThemes);
    final colorFilter = PdfColorFilters.buildPageImageColorFilter(
      mode: _pdfConfig.colorMode,
      readTheme: readTheme,
    );
    final viewerBg = PdfColorFilters.viewerBackgroundColor(
      mode: _pdfConfig.colorMode,
      theme: Theme.of(context),
      readTheme: readTheme,
    );

    final readerWidget = Focus(
      focusNode: _readerFocusNode,
      onKeyEvent: _handleKeyEvent,
      child: Stack(
        children: [
          RepaintBoundary(
            key: _captureBoundaryKey,
            child: Container(
              key: _viewerKey,
              color: viewerBg,
              child: RotatedBox(
                quarterTurns: _pdfConfig.rotationQuarterTurns,
                child: PdfViewer.file(
                  _book.fileFullPath,
                  key: _pdfViewerInnerKey,
                  controller: _pdfController,
                  initialPageNumber: _progressGuard.initialPageNumber,
                  passwordProvider: _requestPassword,
                  params: PdfViewerParams(
                    backgroundColor: viewerBg,
                    layoutStrategy: _buildLayoutStrategy(),
                    panAxis: _buildPanAxis(),
                    paging: _buildPaging(),
                    pageImageColorFilter: colorFilter,
                    onViewerReady: _onViewerReady,
                    onDocumentLoadFinished: (_, succeeded) {
                      if (!succeeded && mounted && !_exitCommitScheduled) {
                        ReaderRoute.markReady(context);
                      }
                    },
                    onInteractionUpdate: (details) {
                      if (details.scale != 1 || details.pointerCount > 1) {
                        _cropApplyToken++;
                      }
                    },
                    onPageChanged: _onPageChanged,
                    onViewSizeChanged: (size, previous, controller) {
                      if (previous != null &&
                          _cropEnabled &&
                          !_split.isAnimating) {
                        _scheduleCrop();
                      }
                    },
                    onGeneralTap: _onGeneralTap,
                    linkHandlerParams: PdfLinkHandlerParams(
                      onLinkTap: _onLinkTap,
                    ),
                    pagePaintCallbacks: [
                      _searchSession.pageTextMatchPaintCallback,
                      _annotationManager.paintPage,
                    ],
                    textSelectionParams: PdfTextSelectionParams(
                      enabled: true,
                      onTextSelectionChange: (_) => _syncSelection(),
                      showContextMenuAutomatically: true,
                    ),
                    buildContextMenu: (ctx, params) {
                      // pdfrx debounces onTextSelectionChange for 300 ms.
                      if (!_hasSelection &&
                          params.textSelectionDelegate.hasSelectedText) {
                        WidgetsBinding.instance
                            .addPostFrameCallback((_) => _syncSelection());
                      }
                      return Positioned.fill(
                        key: const Key('anxPdfContextMenuFill'),
                        child: PdfSelectionMenuHost(
                          clearSelection: _clearTextSelection,
                          results: _selectionResults,
                          quarterTurns: _pdfConfig.rotationQuarterTurns,
                          params: params,
                          controller: _pdfController,
                          book: _book,
                          chapterTitle: chapterTitle,
                          onNoteSaved: (note) {
                            _annotationManager.upsertNote(note);
                            ref.invalidate(bookNotesControllerProvider(_book));
                          },
                          onNoteDeleted: (note) {
                            if (note.id != null) {
                              _annotationManager.removeNoteById(note.id!);
                            } else {
                              _annotationManager.removeNoteByCfi(note.cfi);
                            }
                            ref.invalidate(bookNotesControllerProvider(_book));
                          },
                          onAskAi: (quote) => _showAiChat(quoteContext: quote),
                          onNarrateFromHere: (cfi) =>
                              _startTts(fromLocation: cfi),
                        ),
                      );
                    },
                    loadingBannerBuilder: (ctx, bytesDownloaded, totalBytes) =>
                        Center(
                            child: _reduceMotion &&
                                    (totalBytes == null || totalBytes <= 0)
                                ? Icon(Icons.hourglass_top,
                                    semanticLabel: MaterialLocalizations.of(ctx)
                                        .refreshIndicatorSemanticLabel)
                                : CircularProgressIndicator(
                                    value: totalBytes == null || totalBytes <= 0
                                        ? null
                                        : (bytesDownloaded / totalBytes)
                                            .clamp(0, 1))),
                    errorBannerBuilder: (ctx, error, stackTrace, documentRef) =>
                        Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.error_outline, size: 48),
                            const SizedBox(height: 12),
                            Text(
                              error.toString(),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: _handleBackNavigation,
                              child: Text(L10n.of(ctx).commonOk),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Full-screen pure-text reflow reader view (2-column aware)
          if (_isReflowMode && _isDocumentReady && _totalPages > 0)
            Positioned.fill(
              child: PdfReflowSheet(
                textRevision: _ocrRevision,
                initialPage: _currentPage,
                totalPages: _totalPages,
                colorMode: _pdfConfig.colorMode,
                initialFontSize: _pdfConfig.reflowFontSize,
                loadPageParagraphs: _loadReflowParagraphs,
                columnOrder: _pdfConfig.columnOrder,
                onOrderChanged: (order) =>
                    _updatePdfConfig(_pdfConfig.copyWith(columnOrder: order)),
                onRecognize: (page) => _openOcr(pageNumber: page),
                onCompareOriginal: _showReflowOriginalPage,
                onFontSizeChanged: (nextSize) {
                  _updatePdfConfig(
                    _pdfConfig.copyWith(reflowFontSize: nextSize),
                  );
                },
                onPageChanged: (page) => _goToPageInternal(page),
                onClose: () => setState(() => _isReflowMode = false),
                onAskAi: EnvVar.enableAIFeature
                    ? (prompt) {
                        // A pending original-page preview must not cover chat.
                        _overlayRequest++;
                        _showAiChat(content: prompt);
                      }
                    : null,
              ),
            ),

          // Subtle bottom page indicator when chrome is hidden
          if (_chromeHidden &&
              !_isReflowMode &&
              _isDocumentReady &&
              _totalPages > 0)
            PdfBottomPageIndicator(
              chapterTitle: chapterTitle,
              currentPage: _currentPage,
              totalPages: _totalPages,
              percentage: _percentage,
              colorMode: _pdfConfig.colorMode,
              rotationQuarterTurns: _pdfConfig.rotationQuarterTurns,
              horizontalScrollLock: _pdfConfig.horizontalScrollLock &&
                  _pdfConfig.viewMode == PdfViewMode.verticalScroll,
            ),

          // Navigation history back/forward capsule
          if (_navHistory.hasHistory)
            PdfHistoryCapsule(
              visible: _showHistoryCapsule && !_isReflowMode && _chromeHidden,
              canGoBack: _navHistory.canGoBack,
              canGoForward: _navHistory.canGoForward,
              onBack: _goBackHistory,
              onForward: _goForwardHistory,
              onDismiss: () => setState(() => _showHistoryCapsule = false),
            ),

          // Context menu for tapping an existing persisted annotation
          if (_tappedNote != null && _tappedNoteAnchor != null)
            Positioned.fill(
              child: LayoutBuilder(
                builder: (ctx, constraints) {
                  final tappedNote = _tappedNote!;
                  return PdfContextMenuOverlay(
                    key: ValueKey(tappedNote.id),
                    results: _selectionResults,
                    book: _book,
                    chapterTitle: tappedNote.chapter.isNotEmpty
                        ? tappedNote.chapter
                        : chapterTitle,
                    selectedText: tappedNote.content,
                    anchorCfi: tappedNote.cfi,
                    anchorPoint: _tappedNoteAnchor!,
                    selectionBottomY: _tappedNoteBottomY,
                    viewportSize: constraints.biggest,
                    existingNoteId: tappedNote.id,
                    allowCopy: _document?.permissions?.allowsCopying != false,
                    onNoteSaved: (note) {
                      _annotationManager.upsertNote(note);
                      ref.invalidate(bookNotesControllerProvider(_book));
                    },
                    onNoteDeleted: (note) {
                      if (note.id != null) {
                        _annotationManager.removeNoteById(note.id!);
                      } else {
                        _annotationManager.removeNoteByCfi(note.cfi);
                      }
                      ref.invalidate(bookNotesControllerProvider(_book));
                    },
                    onAskAi: (quote) async {
                      final region = PdfLocator.decodeRegionAnchor(
                        tappedNote.cfi,
                        maxPage: _totalPages > 0 ? _totalPages : null,
                      );
                      final request = ++_overlayRequest;
                      Uint8List? regionPng;
                      if (region != null) {
                        regionPng = await _renderRegionAnchorPng(region);
                      }
                      if (!context.mounted ||
                          request != _overlayRequest ||
                          ModalRoute.isCurrentOf(context) != true) {
                        return;
                      }
                      _showAiChat(
                        quoteContext: quote.copyWith(
                          imageBytes: regionPng,
                          pageNumber: region?.pageNumber ??
                              quote.pageNumber ??
                              _currentPage,
                        ),
                      );
                    },
                    onNarrateFromHere: (cfi) => _startTts(fromLocation: cfi),
                    onDismiss: () {
                      setState(() {
                        _tappedNote = null;
                        _tappedNoteAnchor = null;
                        _tappedNoteBottomY = null;
                      });
                    },
                  );
                },
              ),
            ),
          if (_ocrSelection != null) _buildOcrSelection(_ocrSelection!),
          if (_isRegionCaptureActive)
            PdfRegionCaptureOverlay(
              repaintBoundaryKey: _captureBoundaryKey,
              bookTitle: _book.title,
              currentPage: _currentPage,
              allowCopyText: _document?.permissions?.allowsCopying != false,
              extractTextInViewportRect: _extractTextInViewportRect,
              resolveRegionAnchor: _resolveViewportRectToRegionAnchor,
              onAskAi: (prompt, {imageBytes}) =>
                  _showAiChat(content: prompt, imageBytes: imageBytes),
              onSaveRegionNote: _saveRegionNote,
              onClose: () => setState(() => _isRegionCaptureActive = false),
            ),
        ],
      ),
    );

    final chromeOverlay = PdfReaderChrome(
      visible: !_chromeHidden,
      onDismiss: () => _toggleChrome(false),
      top: PdfTopAppBar(
        title: _book.title,
        isDocumentReady: _isDocumentReady,
        currentZoom: _pdfController.isReady ? _pdfController.currentZoom : 1.0,
        currentBookmarkExists: currentBookmarkExists,
        onBack: _handleBackNavigation,
        onZoomOut: () => _zoomBy(0.8),
        onResetZoom: _resetZoom,
        onZoomIn: () => _zoomBy(1.25),
        onRotateClockwise: _rotateClockwise,
        onOpenThumbnails: () => _openThumbnailGrid(bookmarks),
        onRecognizeText: _openOcr,
        onStartRegionCapture: () {
          _toggleChrome(false);
          setState(() => _isRegionCaptureActive = true);
        },
        indexBook: _book,
        onFindInBook: _findInBook,
        onToggleAiChat: () {
          if (_desktop.showingChat) {
            _toggleChrome(false);
            _desktop.closeTool();
            return;
          }
          if (_splitOpen) {
            _closeSplit();
            return;
          }
          _toggleChrome(false);
          _showAiChat();
        },
        onCopyChapterContent: () async {
          try {
            final content = await _extractCurrentChapterText();
            if (content.isNotEmpty) {
              await Clipboard.setData(ClipboardData(text: content));
            }
            AnxToast.show(
              l10n.readingPageCopiedCharacters(content.length),
            );
          } catch (_) {
            AnxToast.show(l10n.readingPageErrorCopyingContent);
          }
        },
        onToggleBookmark: () => _toggleCurrentPageBookmark(bookmarks),
        onOpenBookDetails: () {
          Navigator.push(
            context,
            readerDetailsRoute((_) => BookDetail(book: _book)),
          );
        },
      ),
      bottom: BottomSheet(
        onClosing: () {},
        enableDrag: false,
        builder: (ctx) {
          final panelBody = ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.52,
            ),
            child: _buildActivePanel(),
          );
          return SafeArea(
            top: false,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 600),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: _reduceMotion
                        ? panelBody
                        : AnimatedSize(
                            duration: const Duration(milliseconds: 170),
                            alignment: Alignment.bottomCenter,
                            curve: Curves.easeOutCubic,
                            child: panelBody,
                          ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.toc),
                        onPressed: _openDrawer,
                      ),
                      IconButton(
                        icon: const Icon(EvaIcons.edit),
                        onPressed: () => _togglePanel(
                          _PdfBottomPanelType.notes,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.data_usage),
                        onPressed: () => _togglePanel(
                          _PdfBottomPanelType.progress,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.color_lens),
                        onPressed: () => _togglePanel(
                          _PdfBottomPanelType.style,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(EvaIcons.headphones),
                        onPressed: () => _togglePanel(
                          _PdfBottomPanelType.tts,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    return PopScope(
      // Scaffold already owns the drawer's local history entry.
      canPop: !_hasOverlay,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _onRoutePopped();
        } else if (ModalRoute.of(context)?.willHandlePopInternally == true) {
          // A split chat can open its own history drawer on this route.
          Navigator.of(context).pop();
        } else if (!_drawerOpen) {
          _dismissOverlay();
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        resizeToAvoidBottomInset: false,
        drawerScrimColor: const Color(0x47000000),
        onDrawerChanged: _directory.onDrawerChanged,
        drawerEdgeDragWidth: ReaderDrawerGuard.edgeWidth(context),
        drawer: _reduceMotion || _desktop.enabled(context)
            ? null
            : _directory.surface(
                _drawer(context, () => _scaffoldKey.currentState?.closeDrawer()),
                modal: false,
              ),
        body: ReaderDesktop(
          controller: _desktop,
          directory: (close) => _drawer(context, close),
          notes: (_) => _buildNotesPanel(desktop: true),
          onOpenChat: _showAiChat,
          protectViewport: _isDocumentReady &&
              _pdfController.isReady &&
              _pdfController.currentZoom > _baselineZoomForCurrentPage() + .15,
          child: Stack(
          children: [
            _directory.protect(_buildSplitView(readerWidget, viewerBg)),
            chromeOverlay,
            Positioned(
              right: 16,
              bottom: 24 + readerNavigationInset(context),
              child: Offstage(offstage: !_chromeHidden, child: const TtsFab()),
            ),
          ],
        ),
        ),
      ),
    );
  }

  void _openDrawer({bool search = false}) {
    if (_desktop.enabled(context)) {
      _drawerFocusSearchToken = search ? _drawerFocusSearchToken + 1 : 0;
      _desktop.showDirectory();
      return;
    }
    _toggleChrome(false);
    _drawerFocusSearchToken = search ? _drawerFocusSearchToken + 1 : 0;
    if (!_reduceMotion) {
      final scaffold = _scaffoldKey.currentState;
      if (scaffold != null) _directory.open(scaffold.openDrawer);
      return;
    }
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: Duration.zero,
      pageBuilder: (ctx, _, __) => Align(
        alignment: AlignmentDirectional.centerStart,
        child: _directory.surface(_drawer(ctx, () {
          if (ctx.mounted && ModalRoute.isCurrentOf(ctx) == true) {
            Navigator.pop(ctx);
          }
        }), modal: true),
      ),
    );
  }

  Widget _drawer(BuildContext context, VoidCallback close) => Drawer(
        width: math.min(MediaQuery.sizeOf(context).width * 0.82, 420),
        child: SafeArea(
          child: ValueListenableBuilder<PdfSearchUiStatus>(
            valueListenable: _searchStatus,
            builder: (_, status, __) => PdfDrawer(
              bookId: _book.id,
              currentPage: _currentPage,
              totalPages: _totalPages,
              currentChapterHref: _chapterHref,
              isDocumentReady: _isDocumentReady,
              searchSession: _searchSession,
              searchStatus: status,
              searchErrorMessage: _searchErrorMessage,
              onGoToPage: (page) => _goToPageInternal(page),
              onGoToHref: _goToHref,
              onGoToSearchMatch: (idx) async {
                if (idx < 0 || idx >= _searchSession.matches.length) {
                  return false;
                }
                _pushHistory(_currentPage);
                final match = _searchSession.matches[idx];
                final selected = await _searchSession.goToMatchOfIndex(idx);
                if (!mounted ||
                    !_pdfController.isReady ||
                    selected < 0 ||
                    selected >= _searchSession.matches.length ||
                    !identical(match, _searchSession.matches[selected])) {
                  return false;
                }
                final targetPage = match.pageNumber;
                if (_pdfController.pageNumber != targetPage) return false;
                _progressGuard.onPageChanged(
                  targetPage,
                  explicitUserAction: true,
                );
                _progressGuard.promoteTarget(explicitlyRequested: true);
                _scheduleProgressSave();
                return true;
              },
              onStartSearch: _startSearch,
              onCancelSearch: _cancelSearch,
              onClearSearch: _clearSearch,
              focusSearchToken: _drawerFocusSearchToken,
              onCloseDrawer: close,
            ),
          ),
        ),
      );

  Widget _buildSplitView(Widget reader, Color viewerBg) {
    final right = Prefs().aiPanelPosition == AiPanelPositionEnum.right;
    if (readerUsesNavigationInset) {
      // Only the pane touching the screen edge needs to clear navigation.
      // Its page indicators, history and reflow must not reserve it again.
      reader = ColoredBox(
        color: viewerBg,
        child: Padding(
          padding: EdgeInsets.only(
              bottom: !right && _aiChat != null
                  ? 0
                  : readerNavigationInset(context)),
          child: MediaQuery.removeViewPadding(
              context: context, removeBottom: true, child: reader),
        ),
      );
    }
    return LayoutBuilder(builder: (context, constraints) {
      final available = right ? constraints.maxWidth : constraints.maxHeight;
      final maximum = math.min(available * .7, right ? 560.0 : 480.0);
      final minimum =
          math.min(maximum, right ? _aiChatMinWidth : _aiChatMinHeight);
      final extent =
          (right ? _aiChatWidth : _aiChatHeight).clamp(minimum, maximum);
      void resize(DragUpdateDetails details) {
        final current =
            (right ? _aiChatWidth : _aiChatHeight).clamp(minimum, maximum);
        final next = (current - details.primaryDelta!).clamp(minimum, maximum);
        setState(() {
          if (right) {
            _aiChatWidth = next;
          } else {
            _aiChatHeight = next;
          }
        });
      }

      void save(DragEndDetails _) {
        if (right) {
          Prefs().aiPanelWidth = _aiChatWidth;
        } else {
          Prefs().aiPanelHeight = _aiChatHeight;
        }
      }

      final axis = right ? Axis.horizontal : Axis.vertical;
      return Flex(
        direction: axis,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: reader),
          if (_aiChat != null)
            IgnorePointer(
              ignoring: !_splitOpen,
              child: SizeTransition(
                sizeFactor: _splitProgress,
                axis: axis,
                alignment: AlignmentDirectional.bottomEnd,
                child: Flex(
                  mainAxisSize: MainAxisSize.min,
                  direction: axis,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    MouseRegion(
                      cursor: right
                          ? SystemMouseCursors.resizeColumn
                          : SystemMouseCursors.resizeRow,
                      child: GestureDetector(
                        key: const ValueKey('pdf-split-divider'),
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragUpdate: right ? resize : null,
                        onVerticalDragUpdate: right ? null : resize,
                        onHorizontalDragEnd: right ? save : null,
                        onVerticalDragEnd: right ? null : save,
                        child: right
                            ? const VerticalDivider(width: 24, thickness: 1)
                            : const Divider(height: 24, thickness: 1),
                      ),
                    ),
                    SizedBox(
                        width: right ? extent : null,
                        height: right ? null : extent,
                        child: _aiChat),
                  ],
                ),
              ),
            ),
        ],
      );
    });
  }

  void _togglePanel(_PdfBottomPanelType panel) {
    if (panel == _PdfBottomPanelType.notes && _desktop.enabled(context)) {
      _desktop.showNotes();
      return;
    }
    setState(() {
      _activePanel = _activePanel == panel ? _PdfBottomPanelType.none : panel;
    });
  }

  Widget _buildNotesPanel({bool desktop = false}) {
    return Column(
      mainAxisSize: desktop ? MainAxisSize.max : MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              icon: const Icon(Icons.crop, size: 18),
              label: Text(L10n.of(context).pdfAreaNoteAction),
              onPressed: _isDocumentReady
                  ? () {
                      if (desktop) _desktop.closeTool();
                      _toggleChrome(false);
                      setState(() => _isRegionCaptureActive = true);
                    }
                  : null,
            ),
          ),
        ),
        Flexible(
          fit: desktop ? FlexFit.tight : FlexFit.loose,
          child: ReadingNotes(
            book: _book,
            onOpenSource: (note) {
              if (desktop) _desktop.openSource();
              _toggleChrome(false);
              final text = noteSourceText(note);
              if (text == null) {
                goToLocation(note.cfi);
              } else {
                unawaited(_jumpToSelectionLocation(note.cfi,
                    recordHistory: true, passageText: text));
              }
            },
          ),
        ),
      ],
    );
  }

  Widget _buildActivePanel() {
    switch (_activePanel) {
      case _PdfBottomPanelType.none:
        return const SizedBox.shrink();
      case _PdfBottomPanelType.notes:
        return _buildNotesPanel();
      case _PdfBottomPanelType.progress:
        return PdfProgressPanel(
          currentPage: _currentPage,
          totalPages: _totalPages,
          chapterTitle: chapterTitle,
          isDocumentReady: _isDocumentReady,
          document: _document,
          onGoToPage: (p) => _goToPageInternal(p),
          onPrevChapter: _prevChapter,
          onNextChapter: _nextChapter,
          onOpenThumbnails: () => _openThumbnailGrid(
            ref.read(BookmarkProvider(_book.id)).valueOrNull ??
                const <BookmarkModel>[],
          ),
        );
      case _PdfBottomPanelType.style:
        return PdfStylePanel(
          config: _pdfConfig,
          document: _document,
          currentPage: _currentPage,
          cropCache: _cropCache,
          currentZoom:
              _pdfController.isReady ? _pdfController.currentZoom : 1.0,
          isDocumentReady: _isDocumentReady,
          hasCustomBookConfig: Prefs().hasCustomPdfConfigForBook(_book.id),
          onConfigChanged: _updatePdfConfig,
          onSaveAsGlobalDefault: () {
            Prefs().pdfConfig = _pdfConfig;
            AnxToast.show(L10n.of(context).pdfConfigSaveAsGlobal);
          },
          onResetToGlobalDefault: () {
            Prefs().resetPdfConfigForBook(_book.id);
            final global = Prefs().pdfConfig;
            _cropCache.clear();
            setState(() => _pdfConfig = global);
            _scheduleCrop();
          },
          onZoomIn: () => _zoomBy(1.25),
          onZoomOut: () => _zoomBy(0.8),
          onResetZoom: _resetZoom,
          onOpenReflow: _openReflowMode,
        );
      case _PdfBottomPanelType.tts:
        return PdfTtsPanel(
          isDocumentReady: _isDocumentReady,
          onStartTts: () => _startTts(),
          onPrevSentence: () async {
            await TtsHandler().playPrevious();
          },
          onNextSentence: () async {
            await TtsHandler().playNext();
          },
          onPrevPage: () async {
            await _ttsAdapter.prevSection();
          },
          onNextPage: () async {
            await _ttsAdapter.nextSection();
          },
        );
    }
  }
}
