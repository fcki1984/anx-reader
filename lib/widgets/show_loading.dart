import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';

/// Dismissing a task's progress must never dismiss a newer page or dialog.
VoidCallback showLoading({String? label}) {
  final nav = navigatorKey.currentState;
  final context = nav?.overlay?.context;
  if (nav == null || context == null || !context.mounted) return () {};
  final reduced = MediaQuery.disableAnimationsOf(context);
  final route = DialogRoute<void>(
    context: context,
    animationStyle: reduced ? AnimationStyle.noAnimation : null,
    builder: (_) => Center(
      child: Material(
        type: MaterialType.transparency,
        child: FilledContainer(
          padding: const EdgeInsets.all(18),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (reduced)
              const Icon(Icons.hourglass_top)
            else
              const CircularProgressIndicator(),
            if (label != null) ...[
              const SizedBox(width: 12),
              Flexible(child: Text(label)),
            ],
          ]),
        ),
      ),
    ),
  );
  nav.push(route);
  return () {
    if (nav.mounted && route.isActive) nav.removeRoute(route);
  };
}
