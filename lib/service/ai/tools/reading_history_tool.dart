import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/input/book_records_input.dart';
import 'package:anx_reader/service/ai/tools/input/reading_history_input.dart';
import 'package:anx_reader/service/ai/tools/repository/reading_history_repository.dart';
import 'base_tool.dart';

class ReadingHistoryTool extends RepositoryTool<ReadingHistoryInput, JsonMap> {
  ReadingHistoryTool(this._repository, {this.context})
      : super(
          name: 'reading_history',
          description:
              'Recorded reading time by book and calendar day. Duration is not evidence of comprehension. Defaults to attached book. Clarify missing or ambiguous books. Totals cover all matching days, records are paginated.',
          inputJsonSchema: const {
            'type': 'object',
            'additionalProperties': false,
            'properties': bookRecordFields
          },
          timeout: const Duration(seconds: 4),
        );
  final ReadingHistoryRepository _repository;
  final AiToolContext? context;

  @override
  ReadingHistoryInput parseInput(JsonMap json) =>
      ReadingHistoryInput.fromJson(json);

  @override
  Future<JsonMap> run(ReadingHistoryInput input) async {
    void check() {
      if (context != null &&
          !SessionTools(context?.sessionId).enabled.contains(name)) {
        throw StateError('Reading history disabled.');
      }
    }

    check();
    final book = await input.resolve(
        attached: context?.sources?.bookId,
        discussion: context?.discussion ?? false,
        readerQuery: context?.readerQuery);
    final page = await _repository.fetchPage(
        bookId: book?.id,
        from: input.from,
        to: input.to,
        limit: input.resolvedLimit(),
        offset: input.offset);
    check();
    final next = input.offset + page.records.length;
    return {
      'bookId': book?.id,
      'from': input.from?.toIso8601String(),
      'to': input.to?.toIso8601String(),
      'totalEntries': page.total,
      'totalReadingDuration': '${page.seconds}s',
      'totalSeconds': page.seconds,
      'offset': input.offset,
      'returned': page.records.length,
      if (next < page.total) 'nextOffset': next,
      'records': page.records,
    };
  }
}

final AiToolDefinition readingHistoryToolDefinition = AiToolDefinition(
  id: 'reading_history',
  displayNameBuilder: (l) => l.aiToolReadingHistoryName,
  descriptionBuilder: (l) => l.aiToolReadingHistoryDescription,
  build: (context) =>
      ReadingHistoryTool(context.readingHistoryRepository, context: context)
          .tool,
);
