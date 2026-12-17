import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

Future<Map<String, dynamic>> reviewChatChanges(
    BuildContext host,
    List<ChatMetadataEdit> edits,
    AiHistoryNotifier history,
    bool Function() authorized) async {
  final l = L10n.of(host);
  final selected = <ChatMetadataEdit>{if (edits.length == 1) edits.single};
  String tags(AiChatHistoryEntry e) =>
      e.tags.isEmpty ? l.chatManageNoTags : e.tags.join(' · ');
  Widget row(ChatMetadataEdit edit, StateSetter refresh) {
    final before = edit.before, after = edit.after;
    final title = ConversationTitle.display(before);
    final date = DateTime.fromMillisecondsSinceEpoch(before.updatedAt);
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: selected.contains(edit),
      onChanged: (v) => refresh(() {
        if (v == true) {
          selected.add(edit);
        } else {
          selected.remove(edit);
        }
      }),
      title: Text(title.isEmpty ? l.aiHistoryUntitled : title),
      subtitle: Text([
        [
          if (before.bookTitle != null) before.bookTitle,
          MaterialLocalizations.of(host).formatShortDate(date)
        ].join(' · '),
        if (before.customTitle != after.customTitle) '→ ${after.customTitle}',
        if (!listEquals(before.tags, after.tags))
          '${tags(before)} → ${tags(after)}',
        if (before.archived != after.archived)
          after.archived ? l.aiHistoryArchive : l.aiHistoryUnarchive,
      ].join('\n')),
    );
  }

  final apply = await showDialog<bool>(
    context: host,
    builder: (ctx) => StatefulBuilder(
        builder: (ctx, refresh) => AlertDialog(
              title: Text(l.chatManageTool),
              scrollable: true,
              content: SizedBox(
                  width: 460,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(l.chatManagePreview),
                    if (edits.length > 1)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: Text(l.aiMemorySelectAll),
                        value: selected.length == edits.length,
                        onChanged: (v) => refresh(() {
                          selected.clear();
                          if (v == true) selected.addAll(edits);
                        }),
                      ),
                    for (final edit in edits) ...[
                      const Divider(),
                      row(edit, refresh)
                    ],
                  ])),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l.commonCancel)),
                FilledButton(
                    onPressed: selected.isEmpty
                        ? null
                        : () => Navigator.pop(ctx, true),
                    child: Text('${l.commonApply} (${selected.length})')),
              ],
            )),
  );
  if (apply != true || !host.mounted) return {'cancelled': true};
  final undo = await history.editMetadataBatch(selected.toList(), authorized);
  final saved = undo != null;
  final result = {'applied': saved ? selected.length : 0};
  if (!host.mounted) return result;
  final revert = await showDialog<bool>(
    context: host,
    builder: (ctx) => AlertDialog(
      title: Text(
          saved ? '${l.commonSaved} · ${selected.length}' : l.chatManageStale),
      actions: [
        if (saved)
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l.commonUndo)),
        FilledButton(
            onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk)),
      ],
    ),
  );
  if (!saved) return {'applied': 0, 'stale': true};
  if (revert != true) return result;
  if (await history.editMetadataBatch(undo, authorized) != null) {
    return {'applied': 0, 'undone': true};
  }
  if (host.mounted) {
    ScaffoldMessenger.of(host)
        .showSnackBar(SnackBar(content: Text(l.chatManageStale)));
  }
  return {...result, 'undoFailed': true};
}
