import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/input/book_records_input.dart';
import 'package:anx_reader/service/ai/tools/input/notes_search_input.dart';
import 'package:anx_reader/service/ai/tools/repository/notes_repository.dart';
import 'package:flutter/material.dart';

import 'base_tool.dart';

class NotesSearchTool extends RepositoryTool<NotesSearchInput, JsonMap> {
  NotesSearchTool(this._repository,
      {this.context, this.confirm = confirmThoughtAccess})
      : super(
          name: 'notes_search',
          description:
              'Find saved annotations, notes or private thoughts. Default to the attached book. '
              'Clarify ambiguous titles; never guess IDs. Use thoughts for the reader’s own posts, '
              'all for annotations plus their posts, discussion only to review replies explicitly. '
              'Only cite actual citation numbers returned with results. AI replies are not reader opinions. For whole-book requests follow nextOffset with the same filters; '
              'report actual coverage and any clipping, denial or remaining offset. Never retry denied access.',
          inputJsonSchema: const {
            'type': 'object',
            'additionalProperties': false,
            'properties': {
              ...bookRecordFields,
              'keyword': {'type': 'string'},
              'chapter': {
                'type': 'string',
                'description': 'Chapter title or a distinctive part.'
              },
              'kind': {
                'type': 'string',
                'description':
                    'Default annotations includes highlights, bookmarks and traditional notes. Use thoughts for private posts, all to also include annotations. content is quoted text, readerNote is personal writing.',
                'enum': [
                  'annotations',
                  'highlights',
                  'notes',
                  'thoughts',
                  'all',
                  'discussion'
                ]
              },
              'thread_note_id': {
                'type': 'integer',
                'description':
                    'Open the root and replies of one discussion by returned noteId. No other filters except book and paging.'
              },
            },
          },
        );

  final NotesRepository _repository;
  final AiToolContext? context;
  final Future<bool> Function(Book?) confirm;
  // Each tool belongs to one turn. Never persist or sync the decision.
  final _consent = <int?, Future<bool>>{};
  bool _declined = false;

  @override
  NotesSearchInput parseInput(JsonMap json) => NotesSearchInput.fromJson(json);

  static final _review = RegExp(
      r'(?:[复復][盘盤]|回[顾顧]|重[读讀]|[查检檢看]|翻|以前|之前|那段|这段|這段|原来|原來).{0,14}(?:[讨討][论論]|[对對][话話])|回[复覆]|答[复覆]|AI.{0,3}(?:回答|回[应應])|\b(?:discussion|replies|thread|responses?)\b',
      caseSensitive: false);
  static final _excludeAi = RegExp(
      r'(?:不|排除|忽略|不要|跳[过過]).{0,8}(?:ai|(?:回[复覆]|答[复覆]|AI.{0,3}回答)|[讨討][论論])|只(?:看|要|查|用)我|\b(?:exclude|without|ignore|no) (?:ai|replies)\b',
      caseSensitive: false);
  static final _digest = RegExp(
      r'(?:整理|[总總][结結]|[汇彙][总總]|[综綜]述).{0,12}(?:[笔筆][记記]|[标標]注|划[线線]|想法)|'
      r'(?:[笔筆][记記]|[标標]注|划[线線]|想法).{0,8}(?:整理|[总總][结結]|[汇彙][总總]|[综綜]述)|'
      r'\b(?:organize|summarize|digest).{0,24}(?:notes|highlights|thoughts)\b',
      caseSensitive: false);

  @override
  Future<JsonMap> run(NotesSearchInput input) async {
    final session = SessionTools(context?.sessionId);
    final query = readerIntent(context?.readerQuery);
    void check() {
      if (context == null) return;
      if (!session.enabled.contains(name)) {
        throw StateError('Note access disabled.');
      }
      if (!session.allowNotesDigest &&
          (_digest.hasMatch(query) ||
              (input.offset > 0 &&
                  (input.keyword ?? '').isEmpty &&
                  (input.chapter ?? '').isEmpty &&
                  input.threadNoteId == null &&
                  input.from == null &&
                  input.to == null))) {
        throw StateError(
            'Whole-book note access disabled. Do not retry with other filters.');
      }
    }

    check();
    final book = await input.resolve(
        attached: context?.sources?.bookId,
        discussion: context?.discussion ?? false,
        readerQuery: context?.readerQuery);
    var kind = input.kind;
    if (kind == NoteSearchKind.discussion &&
        (!_review.hasMatch(query) || _excludeAi.hasMatch(query))) {
      throw StateError(
          'Discussion replies require an explicit review request.');
    }
    var denied = false;
    if (const {
      NoteSearchKind.thoughts,
      NoteSearchKind.all,
      NoteSearchKind.discussion
    }.contains(kind)) {
      check();
      if (_declined ||
          !await _consent.putIfAbsent(book?.id, () => confirm(book))) {
        _declined = true;
        denied = true;
        kind = NoteSearchKind.annotations;
      }
    }
    check();
    if (denied && input.threadNoteId != null) {
      return {
        'thoughtsDenied': true,
        'results': [],
        'reason':
            'Discussion declined; only original annotations are available.'
      };
    }
    final page = await _repository.searchPage(input, book, kind);
    check();
    final results = <JsonMap>[];
    var remaining = 22000;
    for (final item in page.rows) {
      if ((book != null && item.book.id != book.id) ||
          item.book.id != item.note.bookId ||
          (item.note.isAiThought && kind != NoteSearchKind.discussion) ||
          (item.note.isThought &&
              !const {
                NoteSearchKind.thoughts,
                NoteSearchKind.discussion,
                NoteSearchKind.all
              }.contains(kind))) {
        throw StateError('Note outside the permitted scope.');
      }
      final data = item.toMap();
      remaining -= jsonEncode(data).length;
      if (remaining < 0 && results.isNotEmpty) break;
      final citation = context?.sources?.addNote(item.note);
      if (citation != null) data['citation'] = citation;
      results.add(data);
    }
    final next = input.offset + results.length;
    return {
      'bookId': book?.id,
      'kind': kind.name,
      if (denied) 'thoughtsDenied': true,
      'offset': input.offset,
      'returned': results.length,
      'total': page.total,
      if (next < page.total) 'nextOffset': next,
      if (next < page.total)
        'reason': remaining < 0 ? 'response_budget' : 'page_limit',
      'results': results,
    };
  }
}

Future<bool> confirmThoughtAccess(Book? book) async {
  final host = navigatorKey.currentState?.overlay?.context;
  if (host == null || !host.mounted) return false;
  final l = L10n.of(host);
  return await showDialog<bool>(
        context: host,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(l.notesThoughtAccess),
          content: Text(
              '${book == null ? l.notesThoughtLibrary : '${book.title} · ${book.author} (#${book.id})'}\n\n${l.notesThoughtAccessHint}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l.notesThoughtAllow)),
          ],
        ),
      ) ==
      true;
}

final AiToolDefinition notesSearchToolDefinition = AiToolDefinition(
  id: 'notes_search',
  displayNameBuilder: (l) => l.aiToolNotesSearchName,
  descriptionBuilder: (l) => l.notesSearchDescription,
  build: (context) =>
      NotesSearchTool(context.notesRepository, context: context).tool,
);
