import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:flutter/material.dart';

class ChatCompactionDialog extends StatefulWidget {
  const ChatCompactionDialog(
      {super.key, required this.chat, required this.current});
  final ConversationCompaction chat;
  final bool Function() current;
  @override
  State<ChatCompactionDialog> createState() => _ChatCompactionDialogState();
}

class _ChatCompactionDialogState extends State<ChatCompactionDialog> {
  bool _busy = false;
  bool _failed = false;
  late int _capacity = widget.chat.budget;

  @override
  void dispose() {
    widget.chat.cancel();
    super.dispose();
  }

  Future<void> _compact() async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final ok = await widget.chat
          .compact(current: () => mounted && widget.current(), rebuild: true);
      if (mounted) setState(() => _failed = !ok);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final chat = widget.chat;
    final snapshot = chat.saved;
    return AlertDialog(
      scrollable: true,
      title: Text(l.chatCompact),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${chat.provider.title} · ${chat.provider.model}',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          Text(l.chatCompactSize(chat.size)),
          const SizedBox(height: 6),
          Text(l.chatCompactHint),
          if (snapshot != null) ...[
            const Divider(),
            Text(l.chatCompactCount(snapshot.count ~/ 2),
                style: Theme.of(context).textTheme.titleSmall),
            SelectableText(snapshot.text),
            TextButton(
                onPressed: _busy
                    ? null
                    : () async {
                        await chat.clear();
                        if (mounted) setState(() => _failed = false);
                      },
                child: Text(l.chatCompactRemove)),
          ],
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.chatCompactAuto),
            value: chat.automatic,
            onChanged: _busy
                ? null
                : (enabled) async {
                    await chat.setBudget(enabled ? _capacity : null);
                    if (mounted) setState(() {});
                  },
          ),
          Text(l.chatCompactWhen, style: Theme.of(context).textTheme.bodySmall),
          if (chat.automatic)
            DropdownButtonFormField<int>(
              decoration: InputDecoration(labelText: l.chatCompactBudget),
              initialValue: _capacity,
              items: [
                for (final n in ConversationCompaction.budgets)
                  DropdownMenuItem(value: n, child: Text('$n tokens'))
              ],
              onChanged: _busy
                  ? null
                  : (value) async {
                      if (value == null) return;
                      await chat.setBudget(value);
                      if (mounted) setState(() => _capacity = value);
                    },
            ),
          if (!chat.canCompact) Text(l.chatCompactShort),
          if (_failed)
            Text(l.chatCompactFailed,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            Text(l.chatCompactProgress),
          ],
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel)),
        FilledButton(
            onPressed: _busy || !chat.canCompact ? null : _compact,
            child:
                Text(snapshot == null ? l.chatCompactRun : l.chatCompactAgain)),
      ],
    );
  }
}
