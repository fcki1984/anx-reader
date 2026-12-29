import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import '../search/search_settings.dart';
import 'scoped_query.dart';
import '../session_tools.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/tools/apply_book_tags_tool.dart';
import 'package:anx_reader/service/ai/tools/book_content_search_tool.dart';
import 'package:anx_reader/service/ai/tools/books_tags_list_tool.dart';
import 'package:anx_reader/service/ai/tools/bookshelf_lookup_tool.dart';
import 'package:anx_reader/service/ai/tools/bookshelf_organize_tool.dart';
import 'package:anx_reader/service/ai/tools/calculator_tool.dart';
import 'package:anx_reader/service/ai/tools/chapter_content_by_href_tool.dart';
import 'package:anx_reader/service/ai/tools/create_book_note_tool.dart';
import 'package:anx_reader/service/ai/tools/current_book_toc_tool.dart';
import 'package:anx_reader/service/ai/tools/current_chapter_content_tool.dart';
import 'package:anx_reader/service/ai/tools/current_reading_metadata_tool.dart';
import 'package:anx_reader/service/ai/tools/current_time_tool.dart';
import 'chapter_rule_tool.dart';
import 'visualization_tool.dart';
import 'cleanup_rule_tool.dart';
import 'manage_chats_tool.dart';
import 'companion_catalog_tool.dart';
import 'personal_memory_tool.dart';
import 'package:anx_reader/service/ai/tools/notes_search_tool.dart';
import 'package:anx_reader/service/ai/tools/reading_history_tool.dart';
import 'package:anx_reader/service/ai/tools/tags_list_tool.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/book_content_search_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/groups_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/notes_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/reading_history_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/tag_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/tools.dart';

/// Context object shared by AI tools so builders don't need long constructors.
class AiToolContext {
  AiToolContext(
      {required this.ref,
      this.sources,
      this.memoryIds,
      this.readerQuery,
      this.isCurrent,
      this.discussion = false,
      this.sessionId});
  final String? sessionId;
  final Set<String>? memoryIds;
  final bool Function()? isCurrent;
  final String? readerQuery;
  final bool discussion;
  final ChatBookSources? sources;

  final WidgetRef ref;

  late final NotesRepository notesRepository = NotesRepository();
  late final BooksRepository booksRepository = BooksRepository();
  late final BookContentSearchRepository bookContentSearchRepository =
      BookContentSearchRepository(
          booksRepository: booksRepository,
          ref: ref,
          sources: sources,
          readerQuery: readerQuery);
  late final GroupsRepository groupsRepository = GroupsRepository();
  late final ReadingHistoryRepository readingHistoryRepository =
      ReadingHistoryRepository();
  late final TagRepository tagRepository = TagRepository();

  bool get isReading {
    if (sources?.bookId == null) return false;
    final reading = ref.read(currentReadingProvider);
    return reading.isReading && sources!.bookId == reading.book?.id;
  }

  bool get hasCurrentChapter {
    if (!isReading || ref.read(chapterContentBridgeProvider) == null)
      return false;
    final reading = ref.read(currentReadingProvider);
    return reading.book!.isPdf
        ? (reading.chapterCurrentPage ?? 0) > 0
        : reading.chapterHref?.trim().isNotEmpty == true;
  }

  bool get isEpub =>
      isReading &&
      ref
          .read(currentReadingProvider)
          .book!
          .filePath
          .toLowerCase()
          .endsWith('.epub');

  bool permits(String scope) =>
      isCurrent?.call() != false &&
      SessionTools(sessionId).enabled.contains(scope);

  void checkPermission(String scope) {
    if (!permits(scope)) throw StateError('Permission revoked: $scope');
  }

  void checkBook([String? scope]) {
    if (scope != null) checkPermission(scope);
    if (!isReading) throw StateError('The original book is no longer open.');
  }
}

class AiToolDefinition {
  const AiToolDefinition({
    required this.id,
    required this.displayNameBuilder,
    required this.descriptionBuilder,
    required this.build,
    this.agentDescription,
  });

  final String id;
  final String Function(L10n l10n) displayNameBuilder;
  final String Function(L10n l10n) descriptionBuilder;
  final Tool Function(AiToolContext context) build;
  final String? agentDescription;

  String displayName(L10n l10n) => displayNameBuilder(l10n);

  String description(L10n l10n) => descriptionBuilder(l10n);

  String displayNameOrDefault([L10n? l10n]) =>
      l10n == null ? id : displayName(l10n);

  String descriptionOrDefault([L10n? l10n]) {
    if (l10n != null) {
      return description(l10n);
    }
    return agentDescription ?? AiToolRegistry.defaultAgentDescriptionForId(id);
  }
}

class AiToolRegistry {
  static const Map<String, String> _defaultAgentDescriptions = {
    'calculator': 'Evaluate arithmetic expressions accurately.',
    'current_time': 'Get the current local date and time.',
    'create_book_note':
        'Draft a reading note card for user confirmation before saving to SQLite book notes.',
    'book_content_search':
        'Search local book text by exact keyword or semantic meaning. Return source numbers with excerpts.',
    'bookshelf_lookup':
        'Search or list books and groups in the user\'s library.',
    'bookshelf_organize':
        'Propose a bookshelf grouping plan for user confirmation.',
    'notes_search':
        'Find and organize highlights, notes and authorized discussions by book, chapter, keyword, type or date.',
    'reading_history': 'Query reading time statistics and recent sessions.',
    'current_reading_metadata':
        'Get the currently open book\'s title, author, bookId, chapter, and progress.',
    'current_book_toc':
        'Fetch the table of contents for the currently open book.',
    'current_chapter_content':
        'Read the plain-text content of the currently active chapter or PDF page.',
    'chapter_content_by_href':
        'Read a specific chapter\'s content by href from the current book\'s TOC.',
    'tags_list': 'List all tags defined in the library.',
    'books_tags_list': 'List books with their assigned tags.',
    'apply_book_tags':
        'Propose tag edits for books requiring user confirmation.',
  };

  static String defaultAgentDescriptionForId(String id) =>
      _defaultAgentDescriptions[id] ?? 'Assist with $id operations.';

  static final List<AiToolDefinition> _definitions = [
    visualizationToolDefinition,
    calculatorToolDefinition,
    currentTimeToolDefinition,
    createBookNoteToolDefinition,
    bookContentSearchToolDefinition,
    bookshelfLookupToolDefinition,
    bookshelfOrganizeToolDefinition,
    notesSearchToolDefinition,
    chapterRuleToolDefinition,
    cleanupRuleToolDefinition,
    manageChatsToolDefinition,
    companionCatalogToolDefinition,
    personalMemoryToolDefinition,
    readingHistoryToolDefinition,
    currentReadingMetadataToolDefinition,
    currentBookTocToolDefinition,
    currentChapterContentToolDefinition,
    chapterContentByHrefToolDefinition,
    tagsListToolDefinition,
    booksTagsListToolDefinition,
    applyBookTagsToolDefinition,
  ];

  static final Map<String, AiToolDefinition> _definitionMap = {
    for (final def in _definitions) def.id: def,
    tavilySearchDefinition.id: tavilySearchDefinition,
  };

  static List<AiToolDefinition> get definitions =>
      List<AiToolDefinition>.unmodifiable(_definitions);

  static AiToolDefinition? byId(String id) => _definitionMap[id];

  static List<String> defaultEnabledToolIds() => _definitions
      .where((def) => def.id != VisualizationTool.id)
      .map((def) => def.id)
      .toList(growable: false);

  static List<String> sanitizeIds(List<String> ids) {
    final seen = <String>{};
    final filtered = <String>[];
    for (final id in ids) {
      if (id != tavilySearchDefinition.id &&
          _definitionMap.containsKey(id) &&
          seen.add(id)) {
        filtered.add(id);
      }
    }
    return filtered;
  }

  static List<Tool> buildTools(AiToolContext context, List<String> enabledIds,
      {bool allowWeb = false}) {
    final enabled = enabledIds
        .toSet()
        .intersection(SessionTools(context.sessionId).enabled.toSet());
    final scopes = enabled
        .where((id) => switch (id) {
              'book_content_search' => context.discussion
                  ? context.sources?.bookId != null
                  : context.sessionId != null &&
                      context.sources != null &&
                      SearchAgent.book.providerFor(context.sessionId) != null,
              VisualizationTool.id => !context.discussion,
              'manage_chats' =>
                !context.discussion && context.sessionId != null,
              'cleanup_rule' || 'chapter_rule' => context.isEpub,
              'current_chapter_content' => context.hasCurrentChapter,
              'chapter_content_by_href' => context.isReading &&
                  context.ref.read(chapterContentBridgeProvider) != null &&
                  context.ref.read(bookTocProvider).isNotEmpty,
              'create_book_note' ||
              'current_reading_metadata' ||
              'current_book_toc' =>
                context.isReading,
              _ => true,
            })
        .toSet();
    return [
      for (final def in _definitions)
        if (scopes.contains(def.id) &&
            !ScopedQuery.values.any((q) => q.owns(def.id)))
          def.build(context),
      for (final query in ScopedQuery.values)
        if (scopes.any(query.owns))
          ScopedQueryTool(query, context, scopes).tool,
      if (allowWeb &&
          !context.discussion &&
          context.sessionId != null &&
          !SessionTools(context.sessionId).allOff &&
          SessionTools(context.sessionId).web &&
          SearchAgent.web.providerFor(context.sessionId) != null)
        tavilySearchDefinition.build(context),
    ];
  }

  static String displayNameForId(String id, {L10n? l10n}) => switch (id) {
        'read_chapter' => l10n?.aiToolReadChapter ?? id,
        'query_tags' => l10n?.aiToolQueryTags ?? id,
        _ => _definitionMap[id]?.displayNameOrDefault(l10n) ?? id,
      };

  static String descriptionForId(String id, {L10n? l10n}) =>
      _definitionMap[id]?.descriptionOrDefault(l10n) ?? '';
}
