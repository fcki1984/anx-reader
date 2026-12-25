import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Route-local messages must disappear with the page that produced them.
PageRoute<void> settingsRoute(Widget page, {BuildContext? context}) {
  final child = ScaffoldMessenger(child: page);
  if (!Prefs().eInkMode &&
      !(context != null && MediaQuery.disableAnimationsOf(context))) {
    if (defaultTargetPlatform == TargetPlatform.android) {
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
  if (defaultTargetPlatform != TargetPlatform.android &&
      !MediaQuery.disableAnimationsOf(context) &&
      !Prefs().eInkMode) {
    return showCupertinoSheet<void>(
        context: context, scrollableBuilder: (context, _) => builder(context));
  }
  return Navigator.of(context).push<void>(
    settingsRoute(Builder(builder: builder), context: context),
  );
}
