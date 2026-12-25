import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/notes/notes_json.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/utils/epub_cfi.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:file_picker/file_picker.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:flutter/material.dart';

final _activeImports = <int>{};

/// Pick a notes JSON file and import into [book], with match / risk prompts.
Future<int?> importNotesJsonForBook(BuildContext context, Book book) async {
  if (!_activeImports.add(book.id)) return null;
  try {
    return await _pickAndImport(context, book);
  } finally {
    _activeImports.remove(book.id);
  }
}

Future<int?> _pickAndImport(BuildContext context, Book book) async {
  final l10n = L10n.of(context);

  final confirmedRisk = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(l10n.notesJsonImportTitle),
      content: Text(l10n.notesJsonImportRisk),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(l10n.commonConfirm),
        ),
      ],
    ),
  );
  if (confirmedRisk != true) return null;
  if (!context.mounted || !taskPageVisible(context)) {
    return null;
  }

  final FilePickerResult? result;
  try {
    result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['json'],
      withData: true,
    );
  } catch (_) {
    if (context.mounted) AnxToast.show(l10n.notesJsonImportFailed);
    return null;
  }
  if (result == null ||
      result.files.isEmpty ||
      !context.mounted ||
      !taskPageVisible(context)) {
    return null;
  }

  final file = result.files.single;
  final NotesJsonPayload payload;
  try {
    String raw;
    if (file.bytes != null) {
      raw = utf8.decode(file.bytes!);
    } else if (file.path != null) {
      raw = await File(file.path!).readAsString();
    } else {
      AnxToast.show(l10n.notesJsonImportFailed);
      return null;
    }

    payload = NotesJsonPayload.decode(raw);
  } on FileSystemException {
    AnxToast.show(l10n.notesJsonImportFailed);
    return null;
  } catch (e) {
    AnxToast.show(l10n.notesJsonImportInvalid);
    return null;
  }

  final match = matchNotesJsonToBook(payload.book, book);
  if (match == NotesJsonMatchKind.none) {
    if (context.mounted && taskPageVisible(context)) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.notesJsonImportTitle),
          content: Text(l10n.notesJsonImportNoMatch),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(l10n.commonOk),
            ),
          ],
        ),
      );
    }
    return null;
  }

  if (match == NotesJsonMatchKind.fuzzyTitleAuthor) {
    if (!context.mounted || !taskPageVisible(context)) {
      return null;
    }
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.commonAttention),
        content: Text(l10n.notesJsonImportFuzzyWarn),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.commonConfirm),
          ),
        ],
      ),
    );
    if (proceed != true) return null;
  }

  if (!context.mounted || !taskPageVisible(context)) {
    return null;
  }
  final NotesImportResult imported;
  try {
    imported = await applyNotesJsonImport(book, payload.notes);
  } on PendingThoughtReview {
    AnxToast.show(l10n.thoughtReviewFirst);
    return null;
  } catch (_) {
    AnxToast.show(l10n.notesJsonImportFailed);
    return null;
  }
  if (context.mounted && taskPageVisible(context)) {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.notesJsonImportTitle),
        scrollable: true,
        content: Text([
          l10n.notesImportSummary(imported.added, imported.updated,
              imported.duplicates, imported.unlocated),
          l10n.notesImportLocatorHint,
        ].join('\n\n')),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonOk),
          ),
        ],
      ),
    );
  }
  return imported.added + imported.updated;
}

typedef NotesImportResult = ({
  int added,
  int updated,
  int duplicates,
  int unlocated,
});

bool _hasLocation(Book book, String cfi) {
  // A standalone AI note has a persistent ID but no passage to resolve.
  if (RegExp(r'^ai-note:\d+$').hasMatch(cfi)) return true;
  if (book.isPdf) return PdfLocator.extractPageNumber(cfi) != null;
  try {
    if (EpubCfi.bounds(cfi) != null) return true;
  } on FormatException {
    return false;
  }
  // Older exports also carry offsets on element steps.
  return RegExp(r'^epubcfi\((?:/\d+)+(?:!(?:/\d+)+)?:\d+\)$').hasMatch(cfi);
}

// A bookmark and a highlight can coexist on the same page. Thought IDs
// survive local row ID changes and distinguish multiple posts on one range.
(String, String) _identity(BookNote n) => n.isThought
    ? ('thought', n.type)
    : (n.type == 'bookmark' ? 'bookmark' : 'mark', n.cfi);

/// Count only committed writes. Re-importing an unchanged annotation leaves
/// its revision, excerpt provenance and any pending conflict untouched.
Future<NotesImportResult> applyNotesJsonImport(
    Book book, List<BookNote> notes) async {
  final result = await bookNoteDao.transaction((txn) async {
    var added = 0, updated = 0, duplicates = 0, unlocated = 0;
    final rows = await txn.query(BookNoteDao.table,
        where: 'book_id = ?', whereArgs: [book.id], orderBy: 'update_time ASC');
    final existing = {
      for (final n in rows.map(BookNote.fromDb))
        if (n.isThought || BookNoteDao.annotationTypes.contains(n.type))
          _identity(n): n,
    };
    for (final note in notes) {
      final cfi = note.cfi.trim();
      if (!_hasLocation(book, cfi)) {
        unlocated++;
        continue;
      }
      if (!note.isThought && !BookNoteDao.annotationTypes.contains(note.type)) {
        throw const FormatException('Unsupported note type');
      }
      final incoming = BookNote(
        bookId: book.id,
        content: note.content,
        cfi: cfi,
        chapter: note.chapter,
        type: note.type,
        color: note.color,
        readerNote: note.readerNote,
        reference: note.reference,
        createTime: note.createTime ?? DateTime.now(),
        updateTime: note.updateTime,
      );
      final key = _identity(incoming);
      final previous = existing[key];
      if (previous == null) {
        incoming.id = await txn.insert(BookNoteDao.table, incoming.toMap());
        added++;
      } else {
        if (incoming.isThought) {
          duplicates++;
          continue;
        }
        // Match the normal re-highlighting behavior of BookNoteDao.save.
        if (incoming.content.trim().isEmpty) {
          incoming.content = previous.content;
        }
        if (incoming.chapter.trim().isEmpty) {
          incoming.chapter = previous.chapter;
        }
        if ((incoming.readerNote ?? '').trim().isEmpty) {
          incoming.readerNote = previous.readerNote;
        }
        incoming.reference ??= previous.reference;
        incoming.createTime = previous.createTime ?? incoming.createTime;
        if (incoming.type == previous.type &&
            incoming.color == previous.color &&
            incoming.content == previous.content &&
            incoming.chapter == previous.chapter &&
            incoming.readerNote == previous.readerNote &&
            incoming.referenceJson == previous.referenceJson) {
          duplicates++;
          continue;
        }
        incoming.id = previous.id;
        await ThoughtConflicts.checkEditable(txn, previous.id!);
        incoming.excerptSourcesJson = NoteExcerpts.reanchor(previous.readerNote,
            previous.excerptSourcesJson, incoming.readerNote);
        await txn.update(
            BookNoteDao.table,
            {
              ...incoming.toMap(),
              'excerpt_sources_json': incoming.excerptSourcesJson,
            },
            where: 'id = ?',
            whereArgs: [previous.id]);
        updated++;
      }
      existing[key] = incoming;
    }
    return (
      added: added,
      updated: updated,
      duplicates: duplicates,
      unlocated: unlocated
    );
  });
  if (result.added + result.updated > 0) {
    SyncDirtyTracker.instance.markCoreDirty(bookId: book.id);
    bookNoteDao.notifySynced();
  }
  return result;
}
