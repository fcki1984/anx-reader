import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reference_preview.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

String _key(Book book) => SyncKeyBuilder.bookKey(
    fileMd5: book.md5, filePath: book.filePath, title: book.title);

NoteReference notePassage(
        Book book, String cfi, String chapter, String content) =>
    NoteReference(
        bookKey: _key(book),
        bookTitle: book.title,
        author: book.author,
        chapter: chapter,
        cfi: cfi,
        content: content);

// Deliberately session-only. No clipboard access, database entry or backup.
final _staged = <NoteReference>[];

List<NoteReference> get stagedNoteReferences => List.unmodifiable(_staged);

int _stagedIndex(NoteReference ref) => _staged
    .indexWhere((item) => item.bookKey == ref.bookKey && item.cfi == ref.cfi);

void removeStagedNoteReference(NoteReference ref) {
  final index = _stagedIndex(ref);
  if (index >= 0) _staged.removeAt(index);
}

void stageNoteReference(
    BuildContext context, Book book, AiReadingQuoteContext quote) {
  if (!quote.hasText ||
      (quote.cfi ?? '').trim().isEmpty ||
      (quote.bookId != null && book.id != quote.bookId)) {
    return;
  }
  final next = notePassage(
      book, quote.cfi!, quote.chapterTitle ?? '', quote.selectedText!);
  final index = _stagedIndex(next);
  final old = index < 0 ? null : _staged.removeAt(index);
  _staged.insert(0, next);
  final l = L10n.of(context);
  ScaffoldMessenger.of(context)
    ..removeCurrentSnackBar()
    ..showSnackBar(SnackBar(
        content: Text(l.noteReferenceSessionCount(_staged.length)),
        action: SnackBarAction(
            label: l.commonUndo,
            onPressed: () {
              if (!identical(_staged.firstOrNull, next)) return;
              _staged.removeAt(0);
              if (old != null) {
                _staged.insert(index.clamp(0, _staged.length), old);
              }
            })));
}

Future<NoteReference?> chooseNoteReference(
    BuildContext context, Book book, String cfi) {
  final l = L10n.of(context);
  final source = _key(book);
  Future<List<NoteReference>> passages() async {
    final books = {
      for (final b in await bookDao.selectNotDeleteBooks()) b.id: b
    };
    final notes =
        await bookNoteDao.searchBookNotesAdvanced(includeThoughts: true);
    return [
      for (final n in notes)
        if (!n.isAiThought &&
            n.type != 'bookmark' &&
            n.content.trim().isNotEmpty &&
            n.cfi.isNotEmpty)
          if (books[n.bookId] case final b?)
            notePassage(b, n.cfi, n.chapter, n.content)
    ];
  }

  final data = passages();
  var query = '';
  return showReaderSheet<NoteReference>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (ctx) => PointerInterceptor(
        child: Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: FractionallySizedBox(
          heightFactor: .9,
          child: SafeArea(
            child: StatefulBuilder(
              builder: (ctx, update) => FutureBuilder<List<NoteReference>>(
                  future: data,
                  builder: (ctx, result) {
                    // A stored highlight can reappear when its temporary
                    // snapshot is removed. Staging works while notes load.
                    final seen = {(source, cfi)};
                    final items = [
                      ..._staged,
                      ...?result.data,
                    ]
                        .where((p) => seen.add((p.bookKey, p.cfi)))
                        .where((p) => '${p.label} ${p.author} ${p.content}'
                            .toLowerCase()
                            .contains(query))
                        .toList();
                    return CustomScrollView(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      slivers: [
                        SliverToBoxAdapter(
                            child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 18, vertical: 8),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  Expanded(
                                      child: Text(l.noteReferenceAdd,
                                          style: Theme.of(ctx)
                                              .textTheme
                                              .titleLarge)),
                                  const CloseButton(),
                                ]),
                                Text(l.noteReferenceHint,
                                    style: Theme.of(ctx).textTheme.bodySmall),
                                TextField(
                                    decoration: InputDecoration(
                                        prefixIcon: const Icon(Icons.search),
                                        hintText: l.notesQuery),
                                    onChanged: (v) => update(
                                        () => query = v.trim().toLowerCase())),
                              ]),
                        )),
                        if (items.isEmpty ||
                            result.connectionState != ConnectionState.done)
                          SliverToBoxAdapter(
                              child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: result.connectionState !=
                                          ConnectionState.done
                                      ? const Center(
                                          child: CircularProgressIndicator())
                                      : Text(result.hasError
                                          ? l.commonFailed
                                          : l.noteReferenceEmpty))),
                        if (items.isNotEmpty)
                          SliverList.builder(
                              itemCount: items.length,
                              itemBuilder: (ctx, i) {
                                final item = items[i];
                                final pending = _staged.contains(item);
                                return ListTile(
                                  leading: pending
                                      ? IconButton(
                                          icon: const Icon(
                                              Icons.visibility_outlined),
                                          tooltip: l.thoughtOriginal,
                                          onPressed: () => previewNotePassage(
                                              ctx, item,
                                              snapshotOnly: true))
                                      : const Icon(Icons.format_quote),
                                  trailing: pending
                                      ? IconButton(
                                          icon: const Icon(Icons.close),
                                          tooltip: l.commonRemove,
                                          onPressed: () => update(() =>
                                              removeStagedNoteReference(item)))
                                      : null,
                                  title: Text(item.content,
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis),
                                  subtitle: Text([
                                    if (pending) l.noteReferencePending,
                                    item.label
                                  ].join(' · ')),
                                  onTap: () => Navigator.pop(ctx, item),
                                );
                              }),
                      ],
                    );
                  }),
            ),
          )),
    )),
  );
}

/// Resolve by edition, never by a remote row ID or book title alone.
Book? resolveNoteReference(NoteReference passage, List<Book> books) {
  final matches = books.where((b) {
    if (b.isDeleted) return false;
    if (passage.bookKey.startsWith('md5:')) return _key(b) == passage.bookKey;
    return passage.bookKey.startsWith('path:') &&
        SyncKeyBuilder.bookKey(filePath: b.filePath) == passage.bookKey &&
        b.title == passage.bookTitle &&
        b.author == passage.author;
  }).toList();
  if (matches.length != 1) return null;
  final book = matches.single;
  final location = passage.cfi;
  if (book.isPdf
      ? PdfLocator.extractPageNumber(location) == null
      : !location.startsWith('epubcfi(/') || !location.endsWith(')')) {
    return null;
  }
  return book;
}

Future<void> previewNotePassage(BuildContext context, NoteReference passage,
        {bool snapshotOnly = false}) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => Consumer(builder: (ctx, ref, _) {
        final l = L10n.of(ctx);
        return AlertDialog(
          scrollable: true,
          title: Text(passage.label),
          content: SelectableText(passage.content,
              style: const TextStyle(fontSize: 17, height: 1.65)),
          actions: [
            const CloseButton(),
            if (!snapshotOnly)
              FilledButton.tonalIcon(
                icon: const Icon(Icons.menu_book_outlined),
                label: Text(l.notesOpenSource),
                onPressed: () async {
                  final book = resolveNoteReference(
                      passage, await bookDao.selectNotDeleteBooks());
                  final offline =
                      book == null || !await File(book.fileFullPath).exists();
                  if (!ctx.mounted || ModalRoute.isCurrentOf(ctx) != true) {
                    return;
                  }
                  if (offline) {
                    await showDialog<void>(
                        context: ctx,
                        builder: (_) => AlertDialog(
                            content: Text(l.noteReferenceUnavailable),
                            actions: const [CloseButton()]));
                    return;
                  }
                  final reader = ActiveReaderRegistry.current;
                  final epub = readingPageKey.currentState;
                  final navigator = Navigator.of(ctx);
                  if (epub != null) {
                    if (book.isPdf) {
                      await navigator.push(MaterialPageRoute<void>(
                        fullscreenDialog: true,
                        builder: (_) =>
                            PdfReferencePreview(book: book, passage: passage),
                      ));
                      return;
                    }
                    // Even a reference to the primary book is a temporary lookup.
                    // Only the reference pane's Continue action may move it.
                    epub.openNoteReference(book, passage.cfi);
                  } else if (reader != null && reader.book.id == book.id) {
                    reader.goToLocation(passage.cfi);
                  } else {
                    // Open from the library or notes view without changing the saved location.
                    await pushToReadingPage(ref, ctx, book,
                        cfi: passage.cfi,
                        targetText:
                            noteRangeText(passage.cfi, passage.content));
                    return;
                  }
                  navigator.popUntil((r) => r is! PopupRoute);
                },
              ),
          ],
        );
      }),
    );

class NoteReferenceTile extends StatelessWidget {
  const NoteReferenceTile(this.passage, {super.key, this.onRemove});
  final NoteReference passage;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = L10n.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Material(
        color: theme.colorScheme.secondaryContainer.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => previewNotePassage(context, passage),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 6, 7),
            child: Row(children: [
              Icon(Icons.format_quote_rounded,
                  color: theme.colorScheme.primary,
                  semanticLabel: l.noteReferenceOther),
              const SizedBox(width: 8),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text(passage.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium
                            ?.copyWith(color: theme.colorScheme.primary)),
                    Text(passage.content,
                        maxLines: onRemove == null ? 3 : 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            theme.textTheme.bodyMedium?.copyWith(height: 1.5)),
                  ])),
              if (onRemove != null)
                IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: l.commonRemove,
                    onPressed: onRemove)
              else
                const Icon(Icons.open_in_full, size: 16),
            ]),
          ),
        ),
      ),
    );
  }
}
