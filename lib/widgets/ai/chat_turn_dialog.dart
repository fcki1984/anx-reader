import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/chat_turn.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/tools/scoped_query.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Cancel and restoring the parent selection are distinct actions.
Future<({Set<String>? ids})?> chooseChatSkills(BuildContext context,
    {required SessionTools session, required bool turn, Set<String>? initial}) {
  final l = L10n.of(context);
  final available = (turn
          ? LoadReadingSkill.candidates(session)
          : CompanionCatalog.activeSkills)
      .keys
      .toSet();
  var selected = initial?.intersection(available);
  return showDialog<({Set<String>? ids})>(
    context: context,
    builder: (ctx) => StatefulBuilder(
        builder: (_, update) => AlertDialog(
              title: Text(turn ? l.aiTurnSkills : l.aiSessionSkills),
              scrollable: true,
              content: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l.aiSkillsHelp),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                        turn ? l.aiSkillFollowChat : l.aiSkillFollowDevice),
                    trailing: selected == null ? const Icon(Icons.check) : null,
                    onTap: () => update(() => selected = null),
                  ),
                  TextButton(
                    onPressed: () => update(() => selected = {}),
                    child: Text(l.commonNone),
                  ),
                  for (final id in available)
                    CheckboxListTile(
                      key: ValueKey('chat-skill-$id'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(CompanionCatalog.skillLabel(id, l)),
                      value: selected?.contains(id) ?? true,
                      onChanged: (v) => update(() {
                        final ids = selected ??= {...available};
                        if (v == true) {
                          ids.add(id);
                        } else {
                          ids.remove(id);
                        }
                      }),
                    ),
                ],
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, (ids: selected)),
                    child: Text(l.commonConfirm)),
              ],
            )),
  );
}

Future<ChatTurnSelection?> showChatTurnDialog(
    BuildContext context, WidgetRef ref,
    {required SessionTools session,
    required String query,
    required Book? book,
    required int? bookId,
    required List<PersonalMemory> matching,
    ChatTurnSelection? selection}) {
  final l = L10n.of(context);
  final ctx = AiToolContext(
      ref: ref,
      sessionId: session.id,
      readerQuery: toolIntent(query),
      sources: ChatBookSources(bookId));
  final available = AiToolRegistry.buildTools(ctx, session.enabled)
      .expand(ScopedQuery.scopes)
      .where(ChatTurnScope.sourceTools.contains)
      .toSet();
  final candidates = LoadReadingSkill.candidates(session).keys.toSet();
  var skills = selection?.skillIds?.intersection(candidates);
  final sources = selection?.sources?.intersection(available) ?? {...available};
  final memories = {
    for (final m in matching)
      if (selection?.memoryIds?.contains(m.id) != false) m.id
  };
  return showDialog<ChatTurnSelection>(
    context: context,
    builder: (dialog) => StatefulBuilder(
        builder: (_, update) => AlertDialog(
              title: Text(l.aiTurnScope),
              scrollable: true,
              content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l.aiTurnScopeHint),
                    if (candidates.isNotEmpty)
                      ListTile(
                        key: const ValueKey('turn-skills'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(l.aiTurnSkills),
                        subtitle: Text(skills == null
                            ? l.aiSkillFollowChat
                            : '${skills!.length} / ${candidates.length}'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final choice = await chooseChatSkills(dialog,
                              session: session, turn: true, initial: skills);
                          if (choice != null && dialog.mounted) {
                            update(() => skills = choice.ids);
                          }
                        },
                      ),
                    const Divider(),
                    Text(matching.isEmpty
                        ? l.aiTurnMemoryNone
                        : l.aiTurnMemoryHint),
                    for (final m in matching)
                      CheckboxListTile(
                        key: ValueKey('turn-memory-${m.id}'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(m.text),
                        value: memories.contains(m.id),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            memories.add(m.id);
                          } else {
                            memories.remove(m.id);
                          }
                        }),
                      ),
                    const Divider(),
                    Text(bookId == null
                        ? l.toolNoBook
                        : '${l.toolBoundBook} · ${book?.title ?? l.toolSkillMissing} (#$bookId)'),
                    if (bookId == null &&
                        available.contains('book_content_search'))
                      Text(l.aiTurnBookLookup),
                    if (available.contains('notes_search') ||
                        available.contains('reading_history'))
                      Text(l.aiTurnNotesScope),
                    for (final id in available)
                      CheckboxListTile(
                        key: ValueKey('turn-tool-$id'),
                        contentPadding: EdgeInsets.zero,
                        value: sources.contains(id),
                        title:
                            Text(AiToolRegistry.displayNameForId(id, l10n: l)),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            sources.add(id);
                          } else {
                            sources.remove(id);
                          }
                        }),
                      ),
                  ]),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialog),
                    child: Text(l.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(dialog, (
                          skillIds: skills,
                          memoryIds: memories,
                          sources: sources
                        )),
                    child: Text(l.commonConfirm)),
              ],
            )),
  );
}
