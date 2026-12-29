import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';

/// Pure-Dart state machine guarding PDF reading-progress persistence.
///
/// Guarantees:
/// 1. Targeted opens (`widget.cfi != null`, e.g. jumping to a note or search hit)
///    preserve progress until a verified, explicit request to resume.
/// 2. Password cancellation or document open failure NEVER overwrites progress.
/// 3. If a non-empty legacy `lastReadPosition` fails to parse OR points beyond
///    the document's actual page count, display falls back / clamps to a valid
///    page while **preserving** the stored DB value until the user actively
///    navigates to a valid page.
/// 4. Failed DB writes leave [hasPendingRetry] true so the caller can retry
///    without uploading stale state to the cloud library.
class PdfProgressSaveGuard {
  PdfProgressSaveGuard({
    required String rawLastReadPosition,
    String? targetedCfi,
  }) : _isTargetedOpen = targetedCfi != null && targetedCfi.trim().isNotEmpty {
    if (_isTargetedOpen) {
      _parsedInitialPage = PdfLocator.extractPageNumber(targetedCfi!.trim());
      _initialParseFailed = false;
      _initialPageNumber = _parsedInitialPage ?? 1;
    } else {
      final trimmed = rawLastReadPosition.trim();
      if (trimmed.isEmpty) {
        _parsedInitialPage = null;
        _initialParseFailed = false;
        _initialPageNumber = 1;
      } else {
        final parsed = PdfLocator.extractPageNumber(trimmed);
        _parsedInitialPage = parsed;
        _initialParseFailed = parsed == null;
        _initialPageNumber = parsed ?? 1;
      }
    }
    _currentPage = _initialPageNumber;
  }

  bool _isTargetedOpen;
  late int? _parsedInitialPage;
  late bool _initialParseFailed;
  late int _initialPageNumber;

  bool _documentReady = false;
  bool _passwordCancelled = false;
  bool _initialOutOfBounds = false;
  bool _hasUserNavigated = false;
  bool _hasPendingRetry = false;
  int _totalPages = 0;
  int _initialDisplayPage = 1;
  int _currentPage = 1;
  int? _lastSavedPage;

  bool get isTargetedOpen => _isTargetedOpen;

  /// Explicitly turn a validated targeted open into the active reading session.
  /// Call only after the target has resolved in the ready document.
  void promoteTarget({required bool explicitlyRequested}) {
    if (explicitlyRequested && _documentReady && !_passwordCancelled) {
      _isTargetedOpen = false;
      _parsedInitialPage = _currentPage;
      _initialPageNumber = _currentPage;
      _initialDisplayPage = _currentPage;
      _initialOutOfBounds = false;
      _initialParseFailed = false;
      _hasUserNavigated = true;
    }
  }

  bool get isDocumentReady => _documentReady;
  bool get isPasswordCancelled => _passwordCancelled;
  int get initialPageNumber => _initialPageNumber;
  int get totalPages => _totalPages;
  int get currentPage => _currentPage;
  bool get hasPendingRetry => _hasPendingRetry;

  /// Whether the initially opened page was derived from an automatic fallback
  /// (unparseable non-empty legacy position or out-of-range saved page).
  bool get initialPositionWasFallback =>
      !_isTargetedOpen && (_initialParseFailed || _initialOutOfBounds);

  /// A readable fallback page counts as a visit without replacing the old
  /// locator. Targeted reference views only count after explicit promotion.
  bool get canRecordVisit =>
      _documentReady &&
      !_isTargetedOpen &&
      !_passwordCancelled &&
      _currentPage >= 1 &&
      _currentPage <= _totalPages;

  /// Whether the current page is eligible to be persisted to `tb_books`.
  bool get shouldPersistProgress =>
      canRecordVisit && (!initialPositionWasFallback || _hasUserNavigated);

  /// Whether there is an unsaved or failed-to-save progress update pending.
  bool get needsPersistence =>
      shouldPersistProgress &&
      (_hasPendingRetry || _lastSavedPage != _currentPage);

  double get readingPercentage =>
      _totalPages > 0 ? (_currentPage / _totalPages).clamp(0.0, 1.0) : 0.0;

  /// Called once `PdfViewer` reports document ready with [totalPages].
  /// Returns the clamped 1-based page number to display.
  int onDocumentReady(int totalPages) {
    _totalPages = totalPages;
    _documentReady = totalPages > 0;
    if (!_documentReady) {
      _initialDisplayPage = 1;
      _currentPage = 1;
      return 1;
    }

    final parsedInitialPage = _parsedInitialPage;
    _initialOutOfBounds = !_isTargetedOpen &&
        parsedInitialPage != null &&
        (parsedInitialPage < 1 || parsedInitialPage > totalPages);

    _initialDisplayPage = _initialPageNumber.clamp(1, totalPages);
    _currentPage = _initialDisplayPage;
    // A verified, previously saved page is already durable. Reopening or
    // changing fit/zoom must not turn its locator into a new page-only CFI.
    if (!_isTargetedOpen &&
        !initialPositionWasFallback &&
        parsedInitialPage != null) {
      _lastSavedPage = _initialDisplayPage;
    }
    return _initialDisplayPage;
  }

  /// Called when the viewer's current page changes.
  ///
  /// Pass [explicitUserAction] = `true` when triggered by an intentional user
  /// action (TOC tap, slider jump, bookmark tap, link tap, next/prev button).
  /// Automatic viewer settle callbacks on the fallback page do NOT unlock
  /// persistence.
  void onPageChanged(int pageNumber, {bool explicitUserAction = false}) {
    if (!_documentReady || _totalPages <= 0) return;
    if (pageNumber < 1 || pageNumber > _totalPages) return;

    if (explicitUserAction || pageNumber != _initialDisplayPage) {
      _hasUserNavigated = true;
    }
    _currentPage = pageNumber;
  }

  void onPasswordCancelled() {
    _passwordCancelled = true;
    _hasPendingRetry = false;
  }

  void markSaveSucceeded(int savedPage) {
    _lastSavedPage = savedPage;
    if (savedPage == _currentPage) {
      _hasPendingRetry = false;
    }
  }

  void markSaveFailed() {
    if (shouldPersistProgress) {
      _hasPendingRetry = true;
    }
  }
}
