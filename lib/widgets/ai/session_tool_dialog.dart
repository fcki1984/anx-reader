import 'package:anx_reader/widgets/ai/chat_turn_dialog.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/chat_turn.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/tools/scoped_query.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<bool> confirmToolReset(BuildContext context,
    {SessionTools? session}) async {
  final l = L10n.of(context);
  final prefs = Prefs();
  final current = session ?? SessionTools(null);
  final before = current.enabled.toSet();
  final digest = current.allowNotesDigest;
  final after = (session == null
          ? AiToolRegistry.defaultEnabledToolIds()
          : prefs.enabledAiToolIds)
      .toSet();
  final reopens = [
    for (final def in AiToolRegistry.definitions)
      if (after.contains(def.id) && !before.contains(def.id))
        def.displayName(l),
    if (!digest && (session == null || SessionTools(null).allowNotesDigest))
      l.toolWholeNotes,
    if ((session?.allOff == true || session?.skillIds != null) &&
        prefs.useReadingSkills)
      l.aiSkills,
    if (session?.allOff == true && session!.web) l.tavilyTitle,
  ];
  final closes = before.difference(after);
  final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
            title:
                Text(session == null ? l.commonReset : l.chatFollowGlobalTools),
            scrollable: true,
            content: Text([
              l.toolResetHint,
              if (reopens.isEmpty) l.toolResetNone,
              for (final item in reopens) '• $item',
              if (closes.isNotEmpty) l.toolResetCloses,
              for (final id in closes)
                '• ${AiToolRegistry.displayNameForId(id, l10n: l)}',
            ].join('\n')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(l.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(l.commonReset)),
            ],
          ));
  if (accepted != true || !context.mounted) return false;
  if (!setEquals(before, current.enabled.toSet()) ||
      digest != current.allowNotesDigest ||
      session != null && !setEquals(after, prefs.enabledAiToolIds.toSet())) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(l.toolStale)));
    return false;
  }
  if (session == null) {
    prefs.resetEnabledAiTools();
  } else {
    await session.followGlobal();
  }
  return true;
}

Future<void> showSessionToolDialog(BuildContext context, WidgetRef ref,
    {required String sessionId,
    required int? bookId,
    required String query,
    ChatTurnSelection? turnSelection,
    Book? memoryBook}) async {
  final settings = SessionTools(sessionId);
  final l = L10n.of(context);
  final active = ref.read(currentReadingProvider);
  final book = memoryBook?.id == bookId
      ? memoryBook
      : active.isReading && active.book?.id == bookId
          ? active.book
          : null;
  final skillBook = memoryBook?.id == bookId ? memoryBook : null;
  final toolContext = AiToolContext(
      ref: ref,
      sessionId: sessionId,
      readerQuery: toolIntent(query),
      sources: ChatBookSources(bookId, skillBook: skillBook));
  await showDialog<void>(
    context: context,
    builder: (_) => StatefulBuilder(builder: (ctx, refresh) {
      final global = Prefs().enabledAiToolIds.toSet();
      final enabled = settings.enabled.toSet();
      final thisTurn = ChatTurnScope.enabledFor(settings, turnSelection);
      final excluded = l.aiTurnExcluded;
      final candidates = LoadReadingSkill.candidates(settings);
      final tools = AiToolRegistry.buildTools(toolContext, thisTurn.toList(),
          allowWeb: settings.web);
      final skill = switch (true) {
        _ when !Prefs().useReadingSkills => l.toolDisabledGlobally,
        _ when settings.allOff => l.toolDisabledHere,
        _ when CompanionCatalog.methods.isEmpty => l.toolNoSkills,
        _ when candidates.isEmpty => l.toolDisabledHere,
        _
            when candidates.keys.every(
                (id) => turnSelection?.skillIds?.contains(id) == false) =>
          excluded,
        _ => null,
      };
      if (skill == null) tools.add(LoadReadingSkill(sessionId: sessionId).tool);
      final available = tools.expand(ScopedQuery.scopes).toSet();
      final statusOnly = toolAvailabilityForTurn(query, tools, sessionId,
              allowedIds: thisTurn) !=
          null;
      final date = !statusOnly && turnLocalDate(query, thisTurn) != null;
      final hasQuery = toolIntent(query).isNotEmpty;
      final selection = hasQuery && !statusOnly
          ? selectTurnTools(tools, query,
                  offerWeb: true, bookAttached: bookId != null)
              .then((items) => items.map((item) => item.name).toSet())
          : null;
      void update() {
        if (ctx.mounted && context.mounted) refresh(() {});
      }

      return FutureBuilder<Set<String>>(
        future: selection,
        builder: (_, snapshot) {
          String status(String id) {
            if (id == LoadReadingSkill.id && skill != null) return skill;
            if (id == TavilySearchTool.id) {
              if (!TavilySettings.load().available) return l.toolWebSetup;
              if (settings.allOff || !settings.web) return l.toolDisabledHere;
              if (!available.contains(id)) return l.webAgentUnavailable;
            } else if (id != LoadReadingSkill.id) {
              if (!global.contains(id)) return l.toolDisabledGlobally;
              if (!enabled.contains(id)) return l.toolDisabledHere;
              if (!thisTurn.contains(id)) return excluded;
              if (!available.contains(id)) {
                if (id == 'book_content_search')
                  return l.toolSearchModelMissing;
                if (bookId == null) return l.toolNoBook;
                if (!toolContext.isReading) return l.toolOpenBoundBook;
                if (id == 'chapter_content_by_href') return l.toolNoToc;
                if (id == 'current_chapter_content') return l.toolNoChapter;
                return l.toolNeedsEpub;
              }
            }
            if (statusOnly) return l.toolStatusOnly;
            if (date && id == 'current_time') return l.toolDateIncluded;
            if (!hasQuery || snapshot.data == null) return l.toolAvailable;
            return snapshot.data!.contains(ScopedQuery.nameForScope(id))
                ? l.toolMatched
                : l.toolNotMatched;
          }

          return SimpleDialog(
            title: Text(l.chatTurnTools),
            children: [
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text([
                    l.chatLocalToolsHint,
                    if (bookId == null)
                      l.toolNoBook
                    else
                      '${l.toolBoundBook} · ${book?.title ?? l.toolSkillMissing} (#$bookId)',
                  ].join('\n'))),
              if (snapshot.connectionState == ConnectionState.waiting)
                const LinearProgressIndicator(),
              if (!settings.followsGlobal)
                TextButton.icon(
                    icon: const Icon(Icons.restore),
                    label: Text(l.chatFollowGlobalTools),
                    onPressed: () async {
                      await confirmToolReset(ctx, session: settings);
                      update();
                    }),
              SwitchListTile(
                  key: const ValueKey('chat-all-tools'),
                  title: Text(l.chatUseTools),
                  value: !settings.allOff,
                  onChanged: (v) async {
                    await settings.setAllOff(!v);
                    update();
                  }),
              const Divider(),
              ListTile(
                  key: const ValueKey('chat-skill-candidates'),
                  title: Text(l.aiSessionSkills),
                  subtitle: Text([
                    status(LoadReadingSkill.id),
                    if (skill == null && settings.skillIds != null)
                      '${candidates.length} / ${CompanionCatalog.methods.length}',
                  ].join(' · ')),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: settings.allOff || !Prefs().useReadingSkills
                      ? null
                      : () async {
                          final choice = await chooseChatSkills(ctx,
                              session: settings,
                              turn: false,
                              initial: settings.skillIds);
                          if (choice == null || !ctx.mounted) return;
                          await settings.setSkillIds(choice.ids);
                          update();
                        }),
              ListTile(
                  title: Text(l.tavilyTitle),
                  subtitle: Text(status(TavilySearchTool.id))),
              TextButton.icon(
                  icon: const Icon(Icons.tune),
                  label: Text(l.webAgentTitle),
                  onPressed: () async {
                    await showSearchAgentSettings(ctx, SearchAgent.web,
                        sessionId: sessionId);
                    update();
                  }),
              for (final def in AiToolRegistry.definitions) ...[
                SwitchListTile(
                    key: ValueKey('chat-tool-${def.id}'),
                    value: enabled.contains(def.id),
                    title: Text(def.displayName(l)),
                    subtitle: Text([
                      status(def.id),
                      if (def.id == 'book_content_search' && bookId == null)
                        l.toolNoBookQuery,
                      def.description(l),
                    ].join('\n')),
                    onChanged: settings.allOff || !global.contains(def.id)
                        ? null
                        : (v) async {
                            await settings.setEnabled(def.id, v);
                            update();
                          }),
                if (def.id == 'book_content_search' && enabled.contains(def.id))
                  TextButton.icon(
                      icon: const Icon(Icons.tune),
                      label: Text(l.bookAgentTitle),
                      onPressed: () async {
                        await showSearchAgentSettings(ctx, SearchAgent.book,
                            sessionId: sessionId);
                        update();
                      }),
              ],
            ],
          );
        },
      );
    }),
  );
}
