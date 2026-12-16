import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/convert_string_to_uint8list.dart';
import 'package:anx_reader/utils/save_file_to_download.dart';
import 'package:csv/csv.dart';
import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter/services.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/service/notes/notes_json.dart';

enum ExportType { copy, md, txt, csv, json }

Future<void> exportNotes(
  Book book,
  List<BookNote> notesList,
  ExportType exportType, {
  bool mergeChapterHeadings = false,
}) async {
  if (notesList.isEmpty) {
    return;
  }

  final l = L10n.of(navigatorKey.currentContext!);
  String plainText() => _groupNotesByChapter(notesList, mergeChapterHeadings)
      .map((group) => _formatPlainGroup(group, l))
      .join('\n\n');

  switch (exportType) {
    case ExportType.copy:
      var notes = '${book.title}\n\t${book.author}\n\n';
      notes += plainText();

      await Clipboard.setData(ClipboardData(text: notes));
      AnxToast.show(l.notesPageCopied);
      break;

    case ExportType.md:
      final notes = formatNotesMarkdown(book, notesList, l,
          mergeChapterHeadings: mergeChapterHeadings);

      String? filePath = await saveFileToDownload(
          bytes: convertStringToUint8List(notes),
          fileName: '${book.title.replaceAll('\n', ' ')}.md',
          mimeType: 'text/markdown');

      if (filePath != null) {
        AnxToast.show('${l.notesPageExportedTo} $filePath');
      }
      break;

    case ExportType.txt:
      var notes = plainText();
      String? filePath = await saveFileToDownload(
          bytes: convertStringToUint8List(notes),
          fileName: '${book.title}.txt',
          mimeType: 'text/plain');
      if (filePath != null) {
        AnxToast.show('${l.notesPageExportedTo} $filePath');
      }
      break;

    case ExportType.csv:
      final string = formatNotesCsv(book, notesList);
      String? filePath = await saveFileToDownload(
          bytes: Uint8List.fromList(gbk.encode(string)),
          fileName: '${book.title}.csv',
          mimeType: 'text/csv');
      if (filePath != null) {
        AnxToast.show('${l.notesPageExportedTo} $filePath');
      }
      break;

    case ExportType.json:
      final payload = buildNotesJsonExport(book, notesList);
      String? filePath = await saveFileToDownload(
          bytes: convertStringToUint8List(payload.encodePretty()),
          fileName: '${book.title.replaceAll('\n', ' ')}.notes.json',
          mimeType: 'application/json');
      if (filePath != null) {
        AnxToast.show('${l.notesPageExportedTo} $filePath');
      }
      break;
  }
}

class _ChapterGroup {
  final String chapter;
  final List<BookNote> notes;

  _ChapterGroup(this.chapter, this.notes);
}

List<_ChapterGroup> _groupNotesByChapter(
    List<BookNote> notes, bool mergeChapters) {
  if (!mergeChapters) {
    return notes.map((note) => _ChapterGroup(note.chapter, [note])).toList();
  }

  final groups = <_ChapterGroup>[];
  if (notes.isEmpty) return groups;

  String currentChapter = notes.first.chapter;
  List<BookNote> currentNotes = [];

  void pushGroup() {
    groups
        .add(_ChapterGroup(currentChapter, List<BookNote>.from(currentNotes)));
  }

  for (final note in notes) {
    if (currentNotes.isEmpty) {
      currentChapter = note.chapter;
      currentNotes.add(note);
      continue;
    }

    if (note.chapter == currentChapter) {
      currentNotes.add(note);
    } else {
      pushGroup();
      currentChapter = note.chapter;
      currentNotes = [note];
    }
  }

  if (currentNotes.isNotEmpty) {
    pushGroup();
  }

  return groups;
}

String _formatPlainGroup(_ChapterGroup group, L10n l) {
  final buffer = StringBuffer();
  if (group.chapter.isNotEmpty) {
    buffer.writeln(group.chapter);
  }
  for (final note in group.notes) {
    if (note.content.isNotEmpty) {
      buffer.writeln('\t${note.content}');
    }
    if (note.reference case final reference?) {
      buffer.writeln('\t${_referenceTitle(reference, l)}');
      buffer.writeln('\t${reference.content}');
    }
    if (note.readerNote != null && note.readerNote!.isNotEmpty) {
      buffer.writeln('\t\t${note.readerNote}');
    }
    buffer.writeln();
  }
  return buffer.toString().trim();
}

String formatNotesCsv(Book book, List<BookNote> notes) {
  // Keep the original nine columns and order for existing spreadsheets.
  final references = notes.any((note) => note.reference != null);
  return const ListToCsvConverter().convert([
    [
      'Book',
      'Author',
      'Chapter',
      'Content',
      'Reader Note',
      'Type',
      'Color',
      'Create Time',
      'Update Time',
      if (references) ...[
        'Position',
        'Related Book',
        'Related Author',
        'Related Chapter',
        'Related Content',
        'Related Position',
      ],
    ],
    for (final note in notes)
      [
        book.title,
        book.author,
        note.chapter,
        note.content,
        note.readerNote,
        note.type,
        '#${note.color}',
        note.createTime?.toIso8601String(),
        note.updateTime.toIso8601String(),
        if (references) ...[
          note.cfi,
          note.reference?.bookTitle,
          note.reference?.author,
          note.reference?.chapter,
          note.reference?.content,
          note.reference?.cfi,
        ],
      ],
  ]);
}

String _referenceTitle(NoteReference reference, L10n l) => [
      l.notesExportReference,
      reference.bookTitle,
      reference.author,
      reference.chapter,
    ].where((s) => s.trim().isNotEmpty).join(' · ');

/// The input is already selected and sorted. Keep the first occurrence of
/// each discussion in that order. Never fetch an unselected parent from disk.
String formatNotesMarkdown(Book book, List<BookNote> notes, L10n l,
    {bool mergeChapterHeadings = false}) {
  final out = StringBuffer('# ${_oneLine(book.title)}\n\n');
  if (book.author.isNotEmpty) out.writeln('*${_oneLine(book.author)}*\n');
  final discussions = <String, List<BookNote>>{};
  for (final note in notes) {
    if (note.isThought && note.cfi.isNotEmpty) {
      (discussions[note.cfi] ??= []).add(note);
    }
  }

  String? chapter;
  for (final note in notes) {
    final grouped = note.isThought && note.cfi.isNotEmpty;
    final posts = grouped ? discussions.remove(note.cfi) : [note];
    if (posts == null) continue;
    if (note.chapter.isNotEmpty &&
        (!mergeChapterHeadings || note.chapter != chapter)) {
      out.writeln('## ${_oneLine(note.chapter)}\n');
    }
    chapter = note.chapter;
    _writePassage(out, note.content, note.cfi);
    for (final (post, depth) in _threadOrder(posts)) {
      final indent = '  ' * depth;
      final text = post.readerNote;
      final hasText = text != null && text.isNotEmpty;
      if (hasText) {
        final author = post.isAiThought ? l.thoughtAI : l.notesExportReader;
        final detached = depth == 0 && post.replyTo != null;
        final marker = detached ? ' · ${l.notesExportDetached}' : '';
        final lines = const LineSplitter().convert(text);
        out.writeln('$indent- **$author**$marker  ${lines.first}');
        for (final line in lines.skip(1)) {
          out.writeln('$indent  $line');
        }
      }
      final continuation = hasText ? '$indent  ' : indent;
      if (post.content != note.content && post.content.isNotEmpty) {
        out.writeln();
        _writePassage(out, post.content, post.cfi, continuation);
      }
      if (post.reference case final reference?) {
        out.writeln();
        out.writeln(
            '$continuation**${_oneLine(_referenceTitle(reference, l))}**\n');
        _writePassage(out, reference.content, reference.cfi, continuation);
      }
    }
    out.writeln();
  }
  return '${out.toString().trimRight()}\n';
}

String _oneLine(String text) => text.replaceAll(RegExp(r'[\r\n]+'), ' ');

void _writePassage(StringBuffer out, String text, String cfi,
    [String indent = '']) {
  for (final line in const LineSplitter().convert(text)) {
    out.writeln('$indent> $line');
  }
  if (cfi.isNotEmpty) {
    out.writeln('$indent> `${_oneLine(cfi)}`');
  }
  out.writeln();
}

/// Unlike the two-level reader preview, Markdown can show the full ancestry.
/// A cycle or orphan in an imported discussion must not hide a post or loop.
Iterable<(BookNote, int)> _threadOrder(List<BookNote> posts) sync* {
  final byId = {
    for (final post in posts)
      if (post.thoughtId case final id?) id: post,
  };
  final children = <BookNote?, List<BookNote>>{};
  for (final post in posts) {
    final parent = byId[post.replyTo];
    (children[parent] ??= []).add(post);
  }
  final seen = <BookNote>{};
  for (final root in [...?children[null], ...posts]) {
    if (seen.contains(root)) continue;
    final stack = [(root, 0)];
    while (stack.isNotEmpty) {
      final (post, depth) = stack.removeLast();
      if (!seen.add(post)) continue;
      yield (post, depth);
      for (final reply in children[post]?.reversed ?? const <BookNote>[]) {
        stack.add((reply, depth + 1));
      }
    }
  }
}
