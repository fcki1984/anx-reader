import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/book.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A bookmark may contain a shortened preview or the entire first paragraph.
/// Only a range or a PDF rectangle can be highlighted at an exact location.
String? noteSourceText(BookNote note) =>
    note.type == 'bookmark' ? null : noteRangeText(note.cfi, note.content);

String? noteRangeText(String cfi, String content) {
  if (PdfLocator.decodeRegionAnchor(cfi) != null) return content;
  if (content.trim().isEmpty) return null;
  return PdfLocator.decodeSelectionAnchor(cfi) != null ||
          (cfi.startsWith('epubcfi(') && cfi.contains(','))
      ? content
      : null;
}

Future<void> openNoteSource(
        WidgetRef ref, BuildContext context, Book book, BookNote note) =>
    pushToReadingPage(ref, context, book,
        cfi: note.cfi, targetText: noteSourceText(note));
