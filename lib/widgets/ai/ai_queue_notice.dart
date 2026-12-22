import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:flutter/material.dart';

/// One non-interactive countdown, including when the request originates in
/// a dialog, reader sheet or background task. Never include request data.
class AiQueueNotice {
  OverlayEntry? _entry;
  int _seconds = 0;

  void update(int seconds) {
    if (seconds == _seconds) return;
    _seconds = seconds;
    if (seconds == 0) {
      _entry?.remove();
      _entry?.dispose();
      _entry = null;
      return;
    }
    if (_entry != null) {
      _entry!.markNeedsBuild();
      return;
    }
    final overlay = navigatorKey.currentState?.overlay;
    if (overlay == null) return;
    overlay.insert(_entry = OverlayEntry(builder: (context) {
      final l = L10n.of(context);
      final colors = Theme.of(context).colorScheme;
      return Positioned(
        top: 0,
        left: 12,
        right: 12,
        child: IgnorePointer(
          child: SafeArea(
            child: Center(
              child: Material(
                color: colors.inverseSurface,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Text('${l.aiQueuedNext} ${l.commonSeconds(_seconds)}',
                      style: TextStyle(color: colors.onInverseSurface)),
                ),
              ),
            ),
          ),
        ),
      );
    }));
  }
}
