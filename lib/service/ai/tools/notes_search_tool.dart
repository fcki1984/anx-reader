import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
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
              'Cite only returned citation numbers. AI replies are not reader opinions. For a requested full review, use limit 50 and continue at resumeOffset with unchanged filters as needed. '
              'State covered/total, skipped or shortened material and the first unread position. Never claim a full review when complete is false or the requested scope differs. Never retry denied access.',
          inputJsonSchema: {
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
              if (_canReview(readerIntent(context?.readerQuery)))
                'thread_note_id': {
                  'type': 'integer',
                  'minimum': 1,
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
  final _pages = <Record, _NotePages>{};

  @override
  NotesSearchInput parseInput(JsonMap json) => NotesSearchInput.fromJson(json);

  static final _review = RegExp(
      r'(?:[复復][盘盤]|回[顾顧]|重[读讀]|[查检檢看]|翻|以前|之前|那段|这段|這段|原来|原來).{0,14}(?:[讨討][论論]|[对對][话話])|回[复覆]|答[复覆]|AI.{0,3}(?:回答|回[应應])|\b(?:discussion|replies|thread|responses?)\b',
      caseSensitive: false);
  static final _excludeAi = RegExp(
      r'(?:不|排除|忽略|不要|跳[过過]).{0,8}(?:ai|(?:回[复覆]|答[复覆]|AI.{0,3}回答)|[讨討][论論])|只(?:看|要|查|用)我|\b(?:exclude|without|ignore|no) (?:ai|replies)\b',
      caseSensitive: false);
  // Expose an ID filter only for an explicitly requested discussion.
  // Invented placeholders such as zero must never widen a note lookup.
  static bool _canReview(String query) =>
      _review.hasMatch(query) && !_excludeAi.hasMatch(query);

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
    if (kind == NoteSearchKind.discussion && !_canReview(query)) {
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
    final sources = <int, CitationBook?>{};
    var uncited = 0;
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
      if (!sources.containsKey(item.book.id)) {
        sources[item.book.id] = await noteSourceBook(item.book);
        check();
      }
      final citation = context?.sources
          ?.addNote(item.note, item.book, sources[item.book.id]);
      if (citation != null) {
        data['citation'] = citation;
      } else {
        uncited++;
      }
      results.add(data);
    }
    final next = input.offset + results.length;
    final key = (
      book?.id,
      kind,
      input.threadNoteId,
      input.keyword ?? '',
      input.chapter ?? '',
      input.from,
      input.to,
      denied
    );
    final pages = _pages.putIfAbsent(key, _NotePages.new);
    pages.add(input.offset, results, page.total);
    final resume = pages.firstUnread;
    final shortened = pages.shortened;
    final complete = !denied && resume == page.total && shortened == 0;
    return {
      'covered': pages.length,
      'remaining': page.total - pages.length,
      'complete': complete,
      if (resume < page.total) 'resumeOffset': resume,
      if (shortened > 0) 'shortened': shortened,
      if (uncited > 0) 'uncited': uncited,
      if (!complete)
        'coverageNotice':
            'Partial coverage. Do not claim to have read everything. Report covered/total and remaining gaps or excerpts.',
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

/// Keep only positions and identities within one invocation of the assistant.
/// Overlapping pages never double-count a row. If the order has changed, do
/// not combine older positions with a different snapshot.
class _NotePages {
  final _rows = <int, ({int id, String updated, bool clipped})>{};
  int? _total;
  int get length => _rows.length;
  int get shortened => _rows.values.where((row) => row.clipped).length;
  int get firstUnread {
    var position = 0;
    while (_rows.containsKey(position)) {
      position++;
    }
    return position;
  }

  void add(int offset, List<JsonMap> rows, int total) {
    final incoming = {
      for (final (i, row) in rows.indexed)
        offset + i: (
          id: row['noteId'] as int,
          updated: row['updatedAt'] as String,
          clipped: row['clipped'] == true
        ),
    };
    final oldPositions = {
      for (final entry in _rows.entries) entry.value.id: entry.key
    };
    if (_total != total ||
        incoming.entries.any((e) =>
            (_rows.containsKey(e.key) && _rows[e.key] != e.value) ||
            (oldPositions.containsKey(e.value.id) &&
                oldPositions[e.value.id] != e.key))) {
      _rows.clear();
    }
    _total = total;
    _rows.addAll(incoming);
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
