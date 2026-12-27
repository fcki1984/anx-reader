import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:fluttertoast/fluttertoast.dart';

class AnxToast {
  static final FToast fToast = FToast();

  static void init(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) fToast.init(context);
    });
  }

  static void show(String message, {Icon? icon, int duration = 2000}) {
    final context = fToast.context;
    if (context == null || !context.mounted || message.trim().isEmpty) return;
    final instant = MediaQuery.disableAnimationsOf(context) || Prefs().eInkMode;
    fToast.removeQueuedCustomToasts();
    fToast.showToast(
      ignorePointer: true,
      toastDuration: Duration(milliseconds: duration),
      fadeDuration: instant ? Duration.zero : const Duration(milliseconds: 150),
      positionedToastBuilder: (context, child, _) {
        final insets = MediaQuery.viewInsetsOf(context);
        final safe = MediaQuery.viewPaddingOf(context);
        // Re-evaluate the inset even if the keyboard opens after the notice.
        // Leave the active input row immediately above the IME accessible.
        final lift = insets.bottom > 0 ? 64.0 : 24.0;
        return Positioned.fill(
          child: IgnorePointer(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16 + safe.left, 8 + safe.top,
                  16 + safe.right, math.max(insets.bottom, safe.bottom) + lift),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  // FToast wraps the message in Center. Use its intrinsic
                  // height to keep short notices anchored to the bottom.
                  child: IntrinsicHeight(child: child),
                ),
              ),
            ),
          ),
        );
      },
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: instant ? 0 : 7, end: 0),
        duration: instant ? Duration.zero : const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        builder: (_, dy, child) => Transform.translate(
          offset: Offset(0, dy),
          child: child,
        ),
        child: Semantics(
          liveRegion: true,
          child: FilledContainer(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon ?? const Icon(Icons.info_outline, size: 21),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                          height: 1.4,
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
