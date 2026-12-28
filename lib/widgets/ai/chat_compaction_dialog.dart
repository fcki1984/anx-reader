import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/cloud_ai.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/context_window.dart';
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

  String _reason(L10n l, CompactFailure reason) => switch (reason) {
        CompactFailure.unavailable => l.aiSceneUnavailable,
        CompactFailure.invalid => l.compactInvalidResult,
        CompactFailure.overBudget => l.compactOverBudget,
        CompactFailure.output => l.compactOutputExceeded,
        CompactFailure.notShorter => l.chatCompactFailed,
        _ => reason.cause?.label(l) ?? l.compactServiceError,
      };

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final chat = widget.chat;
    final snapshot = chat.saved;
    final config = chat.options;
    final model = config.model(chat.provider);
    final available = model != null && CloudAi.available(model);
    final busy = _busy || chat.running;
    final failure = chat.lastFailure;
    final recalled = chat.recalled;
    final colors = Theme.of(context).colorScheme;
    final hint = Theme.of(context).textTheme.bodySmall;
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
          Text(
              l.compactRecentRisk(
                  AiContextWindow.forProvider(chat.provider).inputTokens),
              style: hint),
          const SizedBox(height: 6),
          Text(chat.paused
              ? l.compactAutoPaused
              : chat.running
                  ? l.compactAutoRunning
                  : chat.automatic
                      ? l.compactAutoOn
                      : l.compactAutoOff),
          if (busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            Text(l.chatCompactProgress),
          ],
          ValueListenableBuilder<CompactProgress>(
              valueListenable: chat.progress,
              builder: (_, progress, child) => progress.requests == 0
                  ? const SizedBox.shrink()
                  : Text(l.compactProgressCount(
                      progress.requests, progress.retries))),
          if (failure != null && !busy)
            Text(l.compactLastFailure(_reason(l, failure)),
                style: TextStyle(color: colors.error))
          else if (_failed && !busy)
            Text(l.chatCompactFailed, style: TextStyle(color: colors.error)),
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
                            builder: (_) =>
                                CompactionSettingsPage(chat: chat.provider)));
                    if (mounted) setState(() {});
                  },
          ),
          Text(l.chatCompactHint),
          if (!chat.canCompact) Text(l.chatCompactShort),
          if (recalled.isNotEmpty) ...[
            const Divider(),
            Text(l.compactRecalled(chat.messages.length ~/ 2),
                style: Theme.of(context).textTheme.titleSmall),
            Text(l.compactRecalledHint, style: hint),
            for (final item in recalled)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('${l.compactTurn} ${item.turn}'),
                children: [
                  SelectableText(
                      '${l.readerSelf}\n${item.reader}\n\n${l.compactAssistant}\n${item.assistant}'),
                ],
              ),
          ],
          if (snapshot != null) ...[
            const Divider(),
            Text(l.chatCompactCount(snapshot.count ~/ 2),
                style: Theme.of(context).textTheme.titleSmall),
            for (final note in [
              ...snapshot.notes.reversed
                  .where((note) => note.kind == CompactKind.correction),
              ...snapshot.notes
                  .where((note) => note.kind != CompactKind.correction),
            ])
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(
                    '${_kind(l, note.kind)} · ${l.compactTurn} ${note.turn}\n${note.text}',
                    style: note.kind == CompactKind.correction
                        ? TextStyle(
                            color: colors.primary, fontWeight: FontWeight.bold)
                        : null),
              ),
          ] else if (chat.hasSnapshot)
            Text(l.compactStale),
          if (chat.hasSnapshot) ...[
            const Divider(),
            Text(l.compactClearHint),
            TextButton(
                onPressed: _busy
                    ? null
                    : () async {
                        await chat.clear();
                        if (mounted) setState(() => _failed = false);
                      },
                child: Text(l.chatCompactRemove)),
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
