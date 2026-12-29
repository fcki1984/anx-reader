import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'ai_routing.dart';
import 'chat_citation.dart';
import 'companion_catalog.dart';
import 'personal_memory.dart';
import 'search/search_settings.dart';
import 'session_tools.dart';
import 'tools/load_reading_skill.dart';
import 'tools/tavily_search_tool.dart';

/// Draft-only restrictions. Null follows this conversation, an empty set
/// excludes everything in that category for one send.
typedef ChatTurnSelection = ({
  Set<String>? skillIds,
  Set<String>? memoryIds,
  Set<String>? sources
});

/// Capture the upper bound before waiting for a history write or queue slot.
/// Current device permissions may shrink it before generation, never enlarge it.
class ChatTurnScope {
  static const sourceTools = {
    'book_content_search',
    'notes_search',
    'reading_history',
    'current_reading_metadata',
    'current_book_toc',
    'current_chapter_content',
    'chapter_content_by_href',
    'bookshelf_lookup',
    'tags_list',
    'books_tags_list',
    'manage_chats',
  };
  ChatTurnScope._(this.tools, this.skills, this._memories, this._bookAgent,
      this._webAgent, this._search);

  factory ChatTurnScope.capture(SessionTools session,
      {required String message,
      Book? book,
      bool image = false,
      ChatTurnSelection? selection}) {
    final enabled = enabledFor(session, selection);
    final web = !session.allOff && session.web;
    return ChatTurnScope._(
      enabled,
      LoadReadingSkill.candidates(session, limit: selection?.skillIds),
      image ? const [] : matching(message, book, selection?.memoryIds),
      enabled.contains('book_content_search')
          ? SearchAgent.book.providerFor(session.id)
          : null,
      web ? SearchAgent.web.providerFor(session.id) : null,
      web ? TavilySettings.load() : null,
    );
  }

  static Set<String> enabledFor(
          SessionTools session, ChatTurnSelection? selection) =>
      session.enabled
          .where((id) =>
              !sourceTools.contains(id) ||
              selection?.sources?.contains(id) != false)
          .toSet();

  final Set<String> tools;
  final Map<String, CatalogDraft> skills;
  final List<PersonalMemory> _memories;
  final AiProvider? _bookAgent, _webAgent;
  final TavilySettings? _search;

  bool canSearch(SessionTools settings, SearchAgent agent) {
    if (agent == SearchAgent.web &&
        (!settings.web || _search?.isCurrent != true)) {
      return false;
    }
    final original = agent == SearchAgent.web ? _webAgent : _bookAgent;
    return original != null &&
        sameAiDestination(agent.providerFor(settings.id), original);
  }

  static List<PersonalMemory> matching(
          String message, Book? book, Set<String>? limit) =>
      PersonalMemory.relevant(ChatCitation.instruction(message), book)
          .where((m) => limit == null || limit.contains(m.id))
          .toList();

  List<PersonalMemory> get memories => [
        for (final m in _memories)
          if (m.isCurrent) m,
      ];
}
