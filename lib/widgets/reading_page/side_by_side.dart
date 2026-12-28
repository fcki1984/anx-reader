import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/book_player/reference_position.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:anx_reader/widgets/reading_page/toc_outline.dart';
import 'package:flutter/material.dart';

Future<Book?> chooseReference(BuildContext context, Book book) {
  return showReaderSheet<Book>(
      context: context,
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 620),
      builder: (context) => Padding(
          padding:
              EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: FractionallySizedBox(
              heightFactor: .82, child: ReferencePicker(current: book))));
}

class ReferencePicker extends StatefulWidget {
  const ReferencePicker({super.key, required this.current});
  final Book current;

  @override
  State<ReferencePicker> createState() => _ReferencePickerState();
}

class _ReferencePickerState extends State<ReferencePicker> {
  String _query = '';
  late final _books = _downloadedBooks();

  Future<List<Book>> _downloadedBooks() async {
    final books = await bookDao.selectNotDeleteBooks();
    final result = <Book>[];
    for (final b in books) {
      if (!mounted) break;
      if (b.id != widget.current.id &&
          b.filePath.toLowerCase().endsWith('.epub') &&
          await File(b.fileFullPath).exists()) {
        result.add(b);
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return SafeArea(
        child: FutureBuilder<List<Book>>(
            future: _books,
            builder: (context, snap) {
              final matches = snap.data
                      ?.where((book) => '${book.title} ${book.author}'
                          .toLowerCase()
                          .contains(_query))
                      .toList() ??
                  [];
              return CustomScrollView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  slivers: [
                    SliverToBoxAdapter(
                        child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              Expanded(
                                  child: Text(l.readerCompare,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleLarge)),
                              const CloseButton(),
                            ]),
                            Text(l.readerReferenceHint,
                                style: Theme.of(context).textTheme.bodyMedium),
                            const SizedBox(height: 12),
                            Material(
                                color: Theme.of(context)
                                    .colorScheme
                                    .secondaryContainer,
                                borderRadius: BorderRadius.circular(14),
                                clipBehavior: Clip.antiAlias,
                                child: ListTile(
                                    leading:
                                        const Icon(Icons.auto_stories_outlined),
                                    title: Text(l.readerSameBook),
                                    subtitle: Text(widget.current.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis),
                                    onTap: () => Navigator.pop(
                                        context, widget.current))),
                            const SizedBox(height: 16),
                            TextField(
                                onChanged: (value) => setState(
                                    () => _query = value.trim().toLowerCase()),
                                decoration: InputDecoration(
                                    prefixIcon: const Icon(Icons.search),
                                    hintText: l.readerOtherBook,
                                    border: const OutlineInputBorder())),
                            if (snap.connectionState != ConnectionState.done)
                              const LinearProgressIndicator(),
                            if (snap.hasError ||
                                (snap.hasData && matches.isEmpty))
                              Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Text(snap.hasError
                                      ? l.commonFailed
                                      : l.bookNoMatches)),
                          ]),
                    )),
                    SliverList.builder(
                        itemCount: matches.length,
                        itemBuilder: (_, i) {
                          final book = matches[i];
                          return ListTile(
                              leading: const Icon(Icons.book_outlined),
                              title: Text(book.title,
                                  maxLines: 2, overflow: TextOverflow.ellipsis),
                              subtitle: Text(book.author,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              trailing: ReferencePosition.read(book) == null
                                  ? null
                                  : const Icon(Icons.history, size: 18),
                              onTap: () => Navigator.pop(context, book));
                        }),
                  ]);
            }));
  }
}

Future<TocItem?> chooseReferenceChapter(
    BuildContext context, List<TocItem> toc, String href,
    {ReaderDrawerGuard? guard}) {
  final outline = TocOutline(expandAll: true);
  return showReaderSheet<TocItem>(
      context: context,
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) {
        final content = SafeArea(
            child: FractionallySizedBox(
                heightFactor: .7,
                child: outline.build(
                    items: toc,
                    currentHref: href,
                    itemBuilder:
                        (_, chapter, ancestors, selected, expanded, toggle) {
                      return ListTile(
                          contentPadding: EdgeInsetsDirectional.only(
                              start: 18 + 14.0 * chapter.level.clamp(0, 5),
                              end: 14),
                          title: Text(chapter.label),
                          selected: selected && chapter.href == href,
                          enabled: chapter.href.isNotEmpty,
                          onTap: () => Navigator.pop(ctx, chapter));
                    })));
        return guard?.surface(content, modal: true) ?? content;
      });
}

/// Keep both platform views mounted when the device rotates or a menu opens.
class ReadingPanes extends StatelessWidget {
  const ReadingPanes(
      {super.key,
      required this.primary,
      this.panelBelow = false,
      this.reference,
      this.toolbar,
      this.onPrimary,
      this.onReference});
  final Widget primary;
  final bool panelBelow;
  final Widget? reference;
  final Widget? toolbar;
  final VoidCallback? onPrimary, onReference;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final wide = box.maxWidth >= 640 &&
            (box.maxWidth > box.maxHeight || box.maxWidth >= 900);
        final colors = Theme.of(context).colorScheme;
        Widget pane(Widget child, {bool aboveReference = false}) {
          if (!readerUsesNavigationInset) return child;
          return MediaQuery.removeViewPadding(
            context: context,
            removeBottom: panelBelow || aboveReference,
            child: child,
          );
        }
        return Flex(
          direction: wide ? Axis.horizontal : Axis.vertical,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
                child: Listener(
                    onPointerDown: (_) => onPrimary?.call(),
                    child: pane(primary,
                        aboveReference: reference != null && !wide))),
            if (reference != null) ...[
              if (wide)
                VerticalDivider(
                    thickness: 1, width: 1, color: colors.outlineVariant),
              Expanded(
                  child: Listener(
                onPointerDown: (_) => onReference?.call(),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (toolbar != null)
                        Material(
                            color: colors.surfaceContainerHigh,
                            child: SafeArea(
                                top: wide, bottom: false, child: toolbar!)),
                      Expanded(child: pane(reference!)),
                    ]),
              )),
            ],
          ],
        );
      });
}

class ReferenceToolbar extends StatelessWidget {
  const ReferenceToolbar(
      {super.key,
      required this.title,
      required this.onChange,
      required this.onClose,
      this.onToc,
      this.onSearch,
      this.onContinue});
  final String title;
  final VoidCallback onClose, onChange;
  final VoidCallback? onToc, onSearch, onContinue;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Row(children: [
      const SizedBox(width: 8),
      Tooltip(
        message: l.readerReferenceHint,
        child: Text(l.readerReferenceBadge,
            style: Theme.of(context)
                .textTheme
                .labelMedium
                ?.copyWith(color: Theme.of(context).colorScheme.primary)),
      ),
      Expanded(
          child: TextButton(
        style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: AlignmentDirectional.centerStart),
        onPressed: onChange,
        child: Row(children: [
          Flexible(
              child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis)),
          const Icon(Icons.expand_more, size: 18),
        ]),
      )),
      IconButton(
          tooltip: l.readingContents,
          icon: const Icon(Icons.format_list_bulleted),
          onPressed: onToc),
      IconButton(
          tooltip: l.readerFind,
          icon: const Icon(Icons.search),
          onPressed: onSearch),
      PopupMenuButton<String>(
          popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
              ? AnimationStyle.noAnimation
              : null,
          tooltip: l.more,
          onSelected: (_) => onContinue?.call(),
          itemBuilder: (context) => [
                PopupMenuItem(
                    value: 'continue',
                    enabled: onContinue != null,
                    child: Text(l.readerContinueHere)),
              ]),
      IconButton(
          tooltip: l.readerEndCompare,
          icon: const Icon(Icons.close),
          onPressed: onClose),
    ]);
  }
}
