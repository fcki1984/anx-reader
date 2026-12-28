import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

/// The PDF selection owns the draft. Looking up the same passage can temporarily
/// remove the field without discarding its text or recreating a database row.
class ReaderNoteMenu extends StatelessWidget {
  const ReaderNoteMenu({
    super.key,
    required this.controller,
    required this.original,
    required this.decoration,
    required this.onSave,
    required this.saving,
  });

  final TextEditingController controller;
  final String original;
  final BoxDecoration decoration;
  final VoidCallback onSave;
  final bool saving;

  @override
  Widget build(BuildContext context) => Expanded(
        child: AnimatedSize(
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
          child: Container(
            constraints: const BoxConstraints(maxHeight: 200),
            decoration: decoration,
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              Expanded(
                child: SingleChildScrollView(
                  child: TextField(
                    controller: controller,
                    autofocus: true,
                    readOnly: saving,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: L10n.of(context).contextMenuAddNoteTips,
                    ),
                    maxLines: 5,
                    minLines: 1,
                    onSubmitted: (_) => onSave(),
                  ),
                ),
              ),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: controller,
                builder: (_, value, child) => value.text.trim() ==
                        original.trim()
                    ? const SizedBox.shrink()
                    : IconButton(
                        icon: const Icon(EvaIcons.checkmark_circle_2_outline),
                        onPressed: saving ? null : onSave,
                      ),
              ),
            ]),
          ),
        ),
      );
}
