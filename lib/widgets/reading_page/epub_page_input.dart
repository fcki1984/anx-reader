import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/reading_page/reader_desktop.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart'
    show PageTurn;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

bool get readerIsEditingText {
  final context = FocusManager.instance.primaryFocus?.context;
  return context?.widget is EditableText ||
      context?.findAncestorWidgetOfExactType<EditableText>() != null;
}

/// One instance per pane. A menu may open while the wheel is coalescing.
class EpubPageInput {
  EpubPageInput(
      {required this.blocked, required this.next, required this.previous});

  final bool Function() blocked;
  final VoidCallback next;
  final VoidCallback previous;
  Timer? _timer;
  double _delta = 0;

  bool get _blocked => blocked() || readerIsEditingText;
  bool get _wheelBlocked {
    if (blocked() || Prefs().pageTurnStyle == PageTurn.scroll) return true;
    if (!readerIsEditingText) return false;
    // The pointer signal was hit-tested on this book. Keep keyboard shortcuts
    // with the editor, but let the reader turn pages behind a docked draft.
    final editor = FocusManager.instance.primaryFocus?.context;
    return editor == null || !ReaderDesktop.inSidebar(editor);
  }

  void onSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    _timer?.cancel();
    if (_wheelBlocked) {
      _delta = 0;
      return;
    }
    _delta += event.scrollDelta.dy;
    _timer = Timer(const Duration(milliseconds: 80), () {
      final delta = _delta;
      _delta = 0;
      if (delta.abs() < 50 || _wheelBlocked) return;
      delta > 0 ? next() : previous();
    });
  }

  bool onShortcut(KeyDownEvent event) {
    if (!Prefs().keyboardShortcutTurnPage || _blocked) return false;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if ((ctrl && event.logicalKey == LogicalKeyboardKey.bracketLeft) ||
        event.character == '\u001b') {
      previous();
      return true;
    }
    if ((ctrl && event.logicalKey == LogicalKeyboardKey.bracketRight) ||
        event.character == '\u001d') {
      next();
      return true;
    }
    return false;
  }

  void cancel() {
    _timer?.cancel();
    _delta = 0;
  }

  void dispose() => cancel();
}
