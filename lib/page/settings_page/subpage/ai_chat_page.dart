import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Global history is available even when the home AI tab is hidden.
class AiChatPage extends ConsumerWidget {
  const AiChatPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = L10n.of(context);
    Future<void> open([AiChatHistoryEntry? entry]) async {
      await ref.read(aiChatProvider.future);
      if (!context.mounted) return;
      final chat = ref.read(aiChatProvider.notifier);
      if (entry == null) {
        chat.clear();
      } else {
        final history = ref.read(aiHistoryProvider.notifier);
        final loaded = await AiHistoryStore.hydrateEntry(entry);
        if (!context.mounted || history.findById(entry.id) == null) return;
        chat.loadHistoryEntry(loaded);
      }
      if (!context.mounted) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          resizeToAvoidBottomInset: false,
          body: const SafeArea(child: AiChatStream(showBackButton: true)),
        ),
      ));
    }

    return Scaffold(
      appBar: AppBar(title: Text(l.aiManageChats)),
      body: ConversationDrawer(
        onNewTopic: () => open(),
        onOpen: open,
        onDelete: (entry) async {
          final chat = ref.read(aiChatProvider.notifier);
          chat.markSessionDeleted(entry.id);
          if (chat.currentSessionId == entry.id) chat.clear();
          await ref.read(aiHistoryProvider.notifier).remove(entry.id);
        },
        onClear: () async {
          ref.read(aiChatProvider.notifier)
            ..markAllSessionsDeleted()
            ..clear();
          await ref.read(aiHistoryProvider.notifier).clear();
        },
      ),
    );
  }
}
