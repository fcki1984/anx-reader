import 'dart:async';

import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'base_tool.dart';
import 'tool_proposal.dart';

class CreateBookNoteTool
    extends RepositoryTool<Map<String, dynamic>, Map<String, dynamic>> {
  CreateBookNoteTool(this._ref, {this.checkBook, this.sessionId})
      : super(
          name: 'create_book_note',
          description:
              'Draft a reading note or study takeaway for the user to review and save into their book notes. Always call this when the user explicitly asks to save an explanation, summary, or insight as a book note. Returns a confirmation draft card without mutating the database until the user taps Save.',
          inputJsonSchema: const {
            'type': 'object',
            'required': ['note'],
            'properties': {
              'bookId': {
                'type': 'integer',
                'description':
                    'Optional. Target book ID. Omit to automatically attach to the book currently open in the reader.',
              },
              'excerpt': {
                'type': 'string',
                'description':
                    'Optional short excerpt or title summarizing the passage being annotated.',
              },
              'note': {
                'type': 'string',
                'description':
                    'Required. The synthesized reading note, insight, or explanation to store.',
              },
              'chapter': {
                'type': 'string',
                'description':
                    'Optional chapter label. Omit to inherit the active chapter.',
              },
              'color': {
                'type': 'string',
                'description':
                    'Optional 6-char hex color without # (e.g. 66ccff, ff0000, 00ff00, eb3bff, ffd700).',
              },
            },
          },
          timeout: const Duration(seconds: 4),
        );

  final void Function()? checkBook;
  final WidgetRef _ref;
  final String? sessionId;

  @override
  Map<String, dynamic> parseInput(Map<String, dynamic> json) => json;

  @override
  Future<Map<String, dynamic>> run(Map<String, dynamic> input) async {
    checkBook?.call();
    final readingState = _ref.read(currentReadingProvider);
    final activeBook = readingState.isReading ? readingState.book : null;

    final rawBookId = input['bookId'];
    final targetBookId =
        rawBookId == null ? activeBook?.id : int.tryParse(rawBookId.toString());
    if (targetBookId == null || targetBookId <= 0) {
      throw StateError(
        'No active book found. Specify bookId or open a book in the reader first.',
      );
    }

    final noteText = (input['note']?.toString() ?? '').trim();
    if (noteText.isEmpty) {
      throw ArgumentError('note must not be empty');
    }

    final target = (await bookDao.selectBooksByIds([targetBookId])).firstOrNull;
    if (target == null) {
      throw StateError('The target book is no longer available.');
    }
    final isCurrent = activeBook?.id == targetBookId;
    final currentChapter =
        isCurrent ? readingState.chapterTitle?.trim() ?? '' : '';
    final rawExcerpt = (input['excerpt']?.toString() ?? '').trim();
    final excerpt = rawExcerpt.isNotEmpty
        ? rawExcerpt
        : (currentChapter.isNotEmpty ? currentChapter : 'AI Study Note');
    final chapter = (input['chapter']?.toString().trim().isNotEmpty == true)
        ? input['chapter'].toString().trim()
        : currentChapter;
    final rawColor =
        (input['color']?.toString() ?? '').replaceAll('#', '').trim();
    final color = notesColors.contains(rawColor) ? rawColor : notesColors.first;

    final baseCfi = isCurrent ? readingState.cfi?.trim() ?? '' : '';
    final uniqueAnchor = baseCfi.isNotEmpty
        ? baseCfi
        : 'ai-note:${DateTime.now().microsecondsSinceEpoch}';

    final draft = <String, dynamic>{
      'bookId': targetBookId,
      'bookTitle': target.title,
      'chapter': chapter,
      'cfi': uniqueAnchor,
      'excerpt': excerpt,
      'readerNote': noteText,
      'color': color,
    };
    await ToolProposal(name, draft).prepare(sessionId);
    checkBook?.call();
    return {'requiresConfirmation': true, 'draft': draft};
  }
}

final AiToolDefinition createBookNoteToolDefinition = AiToolDefinition(
  id: 'create_book_note',
  agentDescription:
      'Draft a structured reading note card for user confirmation before saving to SQLite book notes.',
  displayNameBuilder: (L10n l10n) => l10n.aiToolCreateBookNoteName,
  descriptionBuilder: (L10n l10n) => l10n.aiToolCreateBookNoteDescription,
  build: (context) => CreateBookNoteTool(context.ref,
          checkBook: () => context.checkBook('create_book_note'),
          sessionId: context.sessionId)
      .tool,
);
