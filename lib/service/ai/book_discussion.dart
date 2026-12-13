import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/recall.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:langchain_core/chat_models.dart';

typedef FindPassages = Future<List<BookPassage>> Function(String query);

/// Keep the strongest matches from the book while making room for the
/// chapter the reader is looking at. This second lookup is local.
Future<List<BookPassage>> includeReadingPosition(
    Book book, String? locator, String query, List<BookPassage> hits) async {
  if (locator == null || locator.isEmpty) return hits;
  final nearby = await BookIndex.instance
      .search(book, query, scope: PassageScope.chapter, locator: locator);
  return prioritizeChapter(hits, nearby);
}

List<BookPassage> prioritizeChapter(
    List<BookPassage> hits, List<BookPassage> nearby) {
  final seen = <String>{};
  return [
    for (final p in [
      ...nearby.take(1),
      ...hits.take(3),
      ...nearby.skip(1).take(1),
      ...hits.skip(3)
    ])
      if (seen.add(p.locator)) p
  ].take(8).toList();
}

/// The previous question helps resolve pronouns. Re-run retrieval within the
/// current boundary even when the previous answer pointed farther into the book.
Future<List<BookPassage>> discussionSources(
    String question, String? previous, FindPassages find,
    {List<BookPassage> linked = const []}) async {
  final hits = await find(question);
  if (previous == null || previous == question) return hits;
  final earlier = linked.isNotEmpty ? linked : await find(previous);
  final seen = <String>{};
  return [
    for (final p in [...hits.take(5), ...earlier.take(3), ...hits.skip(5)])
      if (seen.add(p.locator)) p
  ].take(8).toList();
}

String? previousBookQuestion(List<ChatMessage> messages,
    Map<int, BookEvidence> evidence, PassageScope scope) {
  final i = messages.length - 1;
  if (i < 1 ||
      evidence[i]?.scope != scope.name ||
      messages[i - 1] is! HumanChatMessage) return null;
  final text = chatMessageDisplayContent(messages[i - 1])
      .split('\n')
      .map((s) => s.trim())
      .where((s) => !s.startsWith('>') && !s.startsWith('['))
      .join(' ')
      .trim();
  return text.isEmpty ? null : String.fromCharCodes(text.runes.take(256));
}

/// Carry context only when every supporting excerpt is still available
/// inside the current reading boundary. Old reference numbers are stale.
String? verifiedPreviousReply(
    List<ChatMessage> messages,
    Map<int, BookEvidence> evidence,
    PassageScope scope,
    List<BookPassage> sources) {
  if (previousBookQuestion(messages, evidence, scope) == null ||
      messages.last is! AIChatMessage) return null;
  final citations = evidence[messages.length - 1]!.citations;
  if (citations.isEmpty ||
      !citations.every((c) => sources.any((p) => c.quote(p) != null))) {
    return null;
  }
  final text = splitReasoningEnvelope(chatMessageDisplayContent(messages.last))
      .answerContent
      .replaceAll(RegExp(r' *\[\d+\]'), '')
      .trim();
  return text.isEmpty ? null : String.fromCharCodes(text.runes.take(640));
}

class BookDiscussion {
  const BookDiscussion(
      {required this.question,
      required this.sources,
      required this.scope,
      required this.target,
      this.previous,
      this.previousAnswer,
      this.task,
      this.retelling,
      this.recall,
      this.highlight,
      this.selections});

  final String question;
  final List<BookPassage> sources;
  final PassageScope scope;
  final AiProvider target;
  final String? previous;
  final String? previousAnswer;
  final ReadingTask? task;
  final String? retelling;
  final RecallQuery? recall;
  final String? highlight;
  final List<String>? selections;

  static Future<List<BookPassage>> search(Book book, PassageScope scope,
      String? locator, String question, String? previous,
      {required bool keywords, BookEvidence? priorEvidence}) async {
    final linked = <BookPassage>[];
    if (previous != null && priorEvidence?.scope == scope.name) {
      final seen = <String>{};
      for (final c in priorEvidence!.citations) {
        if (!seen.add(c.locator)) continue;
        final checked = await BookIndex.instance.resolve(
            book, c.locator, c.digest,
            scope: scope, boundary: locator);
        if (checked != null && c.quote(checked) != null) linked.add(checked);
        if (linked.length == 3) break;
      }
    }
    final local = keywords ? null : await selectedLocalModel();
    final index = LocalIndex.instance;
    if (local != null && !await index.start(book, local))
      throw const LocalIndexUnavailable();
    final hits = await discussionSources(
        question,
        previous,
        (query) => local == null
            ? BookIndex.instance
                .search(book, query, scope: scope, locator: locator)
            : index.search(book, local, query, scope: scope, locator: locator),
        linked: linked);
    if (scope == PassageScope.whole && previous == null) {
      return includeReadingPosition(book, locator, question, hits);
    }
    return hits;
  }

  Future<CheckedAnswer> answer(String locale, CancelableLangchainRunner runner,
      {String Function(FeedbackKind)? feedbackLabel}) async {
    if (sources.isEmpty) throw const NoBookText();
    if (recall != null && scope != PassageScope.read) {
      throw StateError('Recall requires a verified reading boundary');
    }
    final prompt = bookQuestion(question, sources, locale,
        recall: recall,
        task: task,
        retelling: retelling,
        highlight: highlight,
        previousQuestion: previous,
        previousAnswer: previousAnswer,
        selections: selections);
    // No interactive agent or history here. A tool call could evade the scope.
    final raw = await aiGenerateStream([ChatMessage.humanText(prompt)],
            runner: runner,
            scenario: AiScenario.book,
            route: AiRoute(providerId: target.id, model: target.model))
        .last;
    return checkBookAnswer(splitReasoningEnvelope(raw).answerContent, sources,
        selections: selections,
        recall: recall,
        task: task,
        retelling: retelling,
        feedbackLabel: feedbackLabel);
  }

  AiChatHistoryEntry append({
    required Book book,
    required CheckedAnswer answer,
    required List<ChatMessage> history,
    required AiChatHistoryEntry? entry,
  }) {
    if (answer.status != EvidenceStatus.supported || answer.citations.isEmpty) {
      throw const FormatException('No supported claims');
    }
    final key = book.md5?.trim().isNotEmpty == true
        ? SyncKeyBuilder.bookKey(fileMd5: book.md5, filePath: book.filePath)
        : null;
    if (entry != null &&
        (entry.bookKey != null
            ? entry.bookKey != key
            : entry.bookId != book.id ||
                (entry.bookTitle != null && entry.bookTitle != book.title))) {
      throw StateError('Book changed');
    }
    final now = DateTime.now();
    return AiChatHistoryEntry(
      id: entry?.id ?? now.microsecondsSinceEpoch.toString(),
      serviceId: target.id,
      model: target.model,
      createdAt: entry?.createdAt ?? now.millisecondsSinceEpoch,
      updatedAt: now.millisecondsSinceEpoch,
      completed: true,
      bookId: book.id,
      bookTitle: book.title,
      bookKey: key,
      pinned: entry?.pinned ?? false,
      archived: entry?.archived ?? false,
      customTitle: entry?.customTitle,
      generatedTitle: entry?.generatedTitle,
      fieldUpdates: entry?.fieldUpdates ?? const {},
      messageParents: {
        for (final parent
            in entry?.messageParents.entries ?? const <MapEntry<int, int>>[])
          if (parent.key < history.length) parent.key: parent.value
      },
      messages: [
        ...history,
        ChatMessage.humanText(question),
        ChatMessage.ai(answer.text)
      ],
      evidence: {
        for (final e
            in entry?.evidence.entries ?? const <MapEntry<int, BookEvidence>>[])
          if (e.key < history.length) e.key: e.value,
        history.length + 1:
            BookEvidence(scope: scope.name, citations: answer.citations),
      },
    );
  }
}

class LocalIndexUnavailable implements Exception {
  const LocalIndexUnavailable();
}
