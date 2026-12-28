import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Route-local messages must disappear with the page that produced them.
PageRoute<void> settingsRoute(Widget page, {BuildContext? context}) {
  final child = ScaffoldMessenger(child: page);
  final platform =
      context == null ? defaultTargetPlatform : Theme.of(context).platform;
  final reduced = Prefs().eInkMode ||
      (context != null && MediaQuery.disableAnimationsOf(context));
  if (platform == TargetPlatform.windows) {
    return PageRouteBuilder<void>(
      transitionDuration:
          reduced ? Duration.zero : const Duration(milliseconds: 140),
      reverseTransitionDuration:
          reduced ? Duration.zero : const Duration(milliseconds: 110),
      pageBuilder: (context, _, __) => WindowsSettingsHost(
          onBack: () => Navigator.of(context).maybePop(), child: child),
      transitionsBuilder: (_, animation, __, child) =>
          FadeTransition(opacity: animation, child: child),
    );
  }
  if (!reduced) {
    if (platform == TargetPlatform.android) {
      return MaterialPageRoute<void>(builder: (_) => child);
    }
    return CupertinoPageRoute<void>(builder: (_) => child);
  }
  return PageRouteBuilder<void>(
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (_, __, ___) => child,
  );
}

Future<void> showSettingsSheet(BuildContext context, WidgetBuilder builder) {
  final platform = Theme.of(context).platform;
  if (platform != TargetPlatform.android &&
      platform != TargetPlatform.windows &&
      !MediaQuery.disableAnimationsOf(context) &&
      !Prefs().eInkMode) {
    return showCupertinoSheet<void>(
        context: context, scrollableBuilder: (context, _) => builder(context));
  }
  return Navigator.of(context).push<void>(
    settingsRoute(Builder(builder: builder), context: context),
  );
}

/// Keep Windows wheel/scrollbar behaviour local to settings. An editor gets
/// the first Escape, then the active detail or its caller handles the next.
class WindowsSettingsHost extends StatelessWidget {
  const WindowsSettingsHost(
      {super.key, required this.onBack, required this.child});

  final VoidCallback onBack;
  final Widget child;

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
      behavior: const MaterialScrollBehavior()
          .copyWith(physics: const ClampingScrollPhysics()),
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (event is! KeyDownEvent ||
              event.logicalKey != LogicalKeyboardKey.escape ||
              ModalRoute.isCurrentOf(context) == false) {
            return KeyEventResult.ignored;
          }
          final focus = FocusManager.instance.primaryFocus;
          final editor =
              focus?.context?.findAncestorStateOfType<EditableTextState>();
          if (editor != null && editor.widget.focusNode.hasPrimaryFocus) {
            final composing = editor.widget.controller.value.composing;
            if (composing.isValid && !composing.isCollapsed) {
              // Let the IME handle its candidate window before any ancestor
              // shortcut (including an outer settings route) can pop a page.
              return KeyEventResult.skipRemainingHandlers;
            }
            // End editing without touching the controller or closing a form.
            // Hide a right-click menu even if it lives in the root overlay.
            editor.hideToolbar();
            node.requestFocus();
          } else {
            onBack();
          }
          return KeyEventResult.handled;
        },
        child: child,
      ));
}
