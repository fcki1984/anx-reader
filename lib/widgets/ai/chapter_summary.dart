import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/service/ai/section_summary.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:flutter/material.dart';

/// Old summaries are derived data keyed by edition, section and locale.
/// Only an explicit tap checks the cache. New requests go through book chat.
Future<bool> reviewSavedSummary(
    BuildContext context, Book book, String? locator,
    {BookMemory? memory}) async {
  if (locator == null || locator.isEmpty || !BookIndex.supports(book))
    return false;
  final locale = Localizations.localeOf(context).toLanguageTag();
  final index = BookIndex.instance;
  final l = L10n.of(context);
  String? summary;
  try {
    final key = await index.ensure(book);
    final rows = await index.chapter(key, locator);
    if (rows.isEmpty) return false;
    summary = await (memory ?? BookMemory.instance)
        .read(key.split(':').last, summaryKey(rows.first, locale));
  } catch (_) {
    // A missing cache must not prevent composing a new question.
    return false;
  }
  if (summary == null || !context.mounted) return false;
  final text = summary;
  final chat = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
              title: Text(l.bookFromMemory),
              scrollable: true,
              content: SelectableText(text),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(l.aiChat)),
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l.commonCancel)),
              ]));
  return chat != true;
}

Future<SectionSummary?> prepareChapterSummary(
    BuildContext context, Book book, ChapterTarget target) async {
  final l = L10n.of(context);
  final String text;
  try {
    text = await epubTextRange(book.fileFullPath, target.start, target.end);
    if (text.isEmpty) throw const FormatException();
  } catch (_) {
    if (context.mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.aiSummaryMissing)));
    return null;
  }
  if (!context.mounted) return null;
  final request = SectionSummary(
      target, generatePromptSummaryTheChapter().buildString(), text);
  if (request.requests > 1 &&
      await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                      title: Text(target.title),
                      content: Text(l.aiSummaryParts(request.requests)),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: Text(l.commonCancel)),
                        TextButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: Text(l.aiSummaryMake)),
                      ])) !=
          true) return null;
  return request;
}
