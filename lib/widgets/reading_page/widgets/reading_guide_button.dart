import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

class ReadingGuideButton extends StatelessWidget {
  const ReadingGuideButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        onPressed: onPressed,
        icon: const Icon(Icons.explore_outlined, size: 20),
        label: Text(L10n.of(context).aiReadingGuide),
      ),
    );
  }
}
