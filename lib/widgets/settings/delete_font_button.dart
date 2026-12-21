import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

class DeleteFontButton extends StatelessWidget {
  const DeleteFontButton({super.key, required this.file, required this.delete});

  final File file;
  final Future<void> Function() delete;

  Future<void> _confirm(BuildContext context) async {
    final t = L10n.of(context);
    final prefs = Prefs();
    final name = path.basename(file.path);
    final animation = prefs.eInkMode ? AnimationStyle.noAnimation : null;
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: animation,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(t.appearanceDeleteFont),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(name),
            if (prefs.font.litePath == name)
              Text(t.appearanceFontReadingFallback),
            if (prefs.excerptShareFont.litePath == name)
              Text(t.appearanceFontShareFallback),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await delete();
    } catch (_) {
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        animationStyle: animation,
        builder: (context) => AlertDialog(
          scrollable: true,
          content: Text(t.appearanceFontDeleteFailed),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(t.commonOk),
            ),
          ],
        ),
      );
      return;
    }
    // A successful refresh can have already removed this tile. Recheck both
    // selections so a newer choice made during deletion is never replaced.
    if (prefs.font.litePath == name) {
      prefs.font = FontModel(label: t.followBook, name: 'book', path: 'book');
    }
    if (prefs.excerptShareFont.litePath == name) {
      prefs.excerptShareFont =
          FontModel(label: t.systemFont, name: 'system', path: 'system');
    }
  }

  @override
  Widget build(BuildContext context) => IconButton(
      tooltip: L10n.of(context).commonDelete,
      onPressed: () => _confirm(context),
      icon: const Icon(Icons.delete));
}
