import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/widgets/ai/compaction_settings.dart';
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

  @override
  void initState() {
    super.initState();
    widget.chat.backgroundDone?.then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    widget.chat.cancel();
    super.dispose();
  }

  Future<void> _compact({required bool rebuild}) async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final ok = await widget.chat.compact(
          current: () => mounted && widget.current(), rebuild: rebuild);
      if (mounted) setState(() => _failed = !ok);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _kind(L10n l, CompactKind kind) => switch (kind) {
        CompactKind.source => l.compactSource,
        CompactKind.reader => l.compactReader,
        CompactKind.assistant => l.compactAssistant,
        CompactKind.correction => l.compactCorrection,
        CompactKind.open => l.compactOpen,
        CompactKind.decision => l.compactDecision,
      };

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final chat = widget.chat;
    final snapshot = chat.saved;
    final config = chat.options;
    final model = config.model(chat.provider);
    final available = model != null && model.hasValidKey;
    final busy = _busy || chat.running;
    return AlertDialog(
      scrollable: true,
      title: Text(l.chatCompact),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
              '${l.compactModel} · ${available ? '${model.title} · ${model.model}' : l.aiServiceNotConfigured}',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          Text('${l.chatCompactBudget} · ${chat.budget} tokens'),
          Text(l.chatCompactSize(chat.size)),
          Text('${l.compactRecent} · ${config.recent}'),
          const SizedBox(height: 6),
          Text(l.chatCompactHint),
          if (snapshot != null) ...[
            const Divider(),
            Text(l.chatCompactCount(snapshot.count ~/ 2),
                style: Theme.of(context).textTheme.titleSmall),
            for (final note in snapshot.notes)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(
                    '${_kind(l, note.kind)} · ${l.compactTurn} ${note.turn}\n${note.text}'),
              ),
          ] else if (chat.hasSnapshot)
            Text(l.compactStale),
          if (chat.hasSnapshot)
            TextButton(
                onPressed: _busy
                    ? null
                    : () async {
                        await chat.clear();
                        if (mounted) setState(() => _failed = false);
                      },
                child: Text(l.chatCompactRemove)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.compactPaused),
            value: chat.paused,
            onChanged: _busy
                ? null
                : (enabled) async {
                    await chat.setPaused(enabled);
                    if (mounted) setState(() {});
                  },
          ),
          TextButton.icon(
            icon: const Icon(Icons.tune),
            label: Text(l.compactSettings),
            onPressed: _busy
                ? null
                : () async {
                    await Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) => const CompactionSettingsPage()));
                    if (mounted) setState(() {});
                  },
          ),
          if (!chat.canCompact) Text(l.chatCompactShort),
          if (_failed)
            Text(l.chatCompactFailed,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (busy) ...[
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
        if (chat.hasSnapshot)
          TextButton(
            onPressed: busy || !available || !chat.canCompact
                ? null
                : () => _compact(rebuild: true),
            child: Text(l.chatCompactAgain),
          ),
        if (!chat.hasSnapshot || snapshot != null && chat.end > snapshot.count)
          FilledButton(
            onPressed: busy || !available || !chat.canCompact
                ? null
                : () => _compact(rebuild: false),
            child: Text(l.chatCompactRun),
          ),
      ],
    );
  }
}
