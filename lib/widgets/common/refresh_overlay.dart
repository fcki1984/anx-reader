import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

/// Leave the last result in place, but prevent actions on stale content.
class RefreshOverlay extends StatelessWidget {
  const RefreshOverlay({
    super.key,
    required this.loading,
    required this.onRetry,
    required this.child,
  });

  final bool loading;
  final VoidCallback? onRetry;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final blocked = loading || onRetry != null;
    return Stack(
      alignment: Alignment.topCenter,
      children: [
        ExcludeFocus(
          excluding: blocked,
          child: ExcludeSemantics(
            excluding: blocked,
            child: AbsorbPointer(absorbing: blocked, child: child),
          ),
        ),
        if (blocked)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: Theme.of(context)
                    .colorScheme
                    .surface
                    .withValues(alpha: .36),
              ),
            ),
          ),
        if (loading)
          const RefreshProgress()
        else if (onRetry != null)
          FilledButton.tonalIcon(
            onPressed: onRetry,
            icon: const Icon(Icons.error_outline),
            label: Text(L10n.of(context).commonRetry),
          ),
      ],
    );
  }
}

class RefreshProgress extends StatelessWidget {
  const RefreshProgress({super.key});

  @override
  Widget build(BuildContext context) {
    final label =
        MaterialLocalizations.of(context).refreshIndicatorSemanticLabel;
    return MediaQuery.disableAnimationsOf(context)
        ? Icon(Icons.hourglass_top, semanticLabel: label)
        : LinearProgressIndicator(semanticsLabel: label);
  }
}
