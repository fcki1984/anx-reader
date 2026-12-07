import 'package:flutter/services.dart';

enum PdfKeyboardAction {
  none,
  nextPage,
  prevPage,
  firstPage,
  lastPage,
  toggleChrome,
  dismissOverlay,
  openSearch,
  openJumpToPage,
  zoomIn,
  zoomOut,
  resetZoom,
  rotateClockwise,
  historyBack,
  historyForward,
}

/// Pure, unit-testable keyboard & shortcut resolver for the native PDF reader
/// covering both Windows/macOS/Linux desktop shortcuts and mobile volume keys.
class PdfKeyboardHandler {
  const PdfKeyboardHandler._();

  static PdfKeyboardAction resolveKeyDown({
    required LogicalKeyboardKey logicalKey,
    required PhysicalKeyboardKey physicalKey,
    required bool isControlOrMetaPressed,
    required bool isAltPressed,
    required bool chromeHidden,
    required bool keyboardShortcutTurnPage,
    required bool volumeKeyTurnPage,
    bool isRightToLeft = false,
  }) {
    // Escape always dismisses active overlays/selection/chrome cleanly.
    if (logicalKey == LogicalKeyboardKey.escape) {
      return PdfKeyboardAction.dismissOverlay;
    }

    // Desktop command/control shortcuts work whether chrome is shown or hidden.
    if (isControlOrMetaPressed) {
      if (logicalKey == LogicalKeyboardKey.keyF) {
        return PdfKeyboardAction.openSearch;
      }
      if (logicalKey == LogicalKeyboardKey.keyG) {
        return PdfKeyboardAction.openJumpToPage;
      }
      if (logicalKey == LogicalKeyboardKey.equal ||
          logicalKey == LogicalKeyboardKey.add ||
          logicalKey == LogicalKeyboardKey.numpadAdd) {
        return PdfKeyboardAction.zoomIn;
      }
      if (logicalKey == LogicalKeyboardKey.minus ||
          logicalKey == LogicalKeyboardKey.numpadSubtract) {
        return PdfKeyboardAction.zoomOut;
      }
      if (logicalKey == LogicalKeyboardKey.digit0 ||
          logicalKey == LogicalKeyboardKey.numpad0) {
        return PdfKeyboardAction.resetZoom;
      }
      if (logicalKey == LogicalKeyboardKey.keyR) {
        return PdfKeyboardAction.rotateClockwise;
      }
      if (keyboardShortcutTurnPage) {
        if (logicalKey == LogicalKeyboardKey.bracketLeft) {
          return PdfKeyboardAction.prevPage;
        }
        if (logicalKey == LogicalKeyboardKey.bracketRight) {
          return PdfKeyboardAction.nextPage;
        }
      }
      return PdfKeyboardAction.none;
    }

    // Alt + ArrowLeft/ArrowRight navigates jump history (browser convention).
    if (isAltPressed) {
      if (logicalKey == LogicalKeyboardKey.arrowLeft) {
        return PdfKeyboardAction.historyBack;
      }
      if (logicalKey == LogicalKeyboardKey.arrowRight) {
        return PdfKeyboardAction.historyForward;
      }
      return PdfKeyboardAction.none;
    }

    // Navigation shortcuts below only apply when reading chrome is hidden so
    // inputs inside panels/dialogs keep normal key handling.
    if (!chromeHidden) {
      return PdfKeyboardAction.none;
    }

    if (logicalKey == LogicalKeyboardKey.home) {
      return PdfKeyboardAction.firstPage;
    }
    if (logicalKey == LogicalKeyboardKey.end) {
      return PdfKeyboardAction.lastPage;
    }
    if (logicalKey == LogicalKeyboardKey.pageDown ||
        logicalKey == LogicalKeyboardKey.space) {
      return PdfKeyboardAction.nextPage;
    }
    if (logicalKey == LogicalKeyboardKey.pageUp) {
      return PdfKeyboardAction.prevPage;
    }
    if (logicalKey == LogicalKeyboardKey.arrowRight) {
      return isRightToLeft
          ? PdfKeyboardAction.prevPage
          : PdfKeyboardAction.nextPage;
    }
    if (logicalKey == LogicalKeyboardKey.arrowLeft) {
      return isRightToLeft
          ? PdfKeyboardAction.nextPage
          : PdfKeyboardAction.prevPage;
    }
    if (logicalKey == LogicalKeyboardKey.enter) {
      return PdfKeyboardAction.toggleChrome;
    }
    if (volumeKeyTurnPage) {
      if (physicalKey == PhysicalKeyboardKey.audioVolumeUp) {
        return PdfKeyboardAction.prevPage;
      }
      if (physicalKey == PhysicalKeyboardKey.audioVolumeDown) {
        return PdfKeyboardAction.nextPage;
      }
    }
    return PdfKeyboardAction.none;
  }
}
