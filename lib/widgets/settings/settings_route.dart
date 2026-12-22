import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Route-local messages must disappear with the page that produced them.
PageRoute<void> settingsRoute(Widget page) {
  final child = ScaffoldMessenger(child: page);
  if (!Prefs().eInkMode) {
    return CupertinoPageRoute<void>(builder: (_) => child);
  }
  return PageRouteBuilder<void>(
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (_, __, ___) => child,
  );
}
