import 'dart:io';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/service/book_player/local_book_chapter.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/bookshelf/book_sync_status_icon.dart';
import 'package:anx_reader/widgets/bookshelf/continue_reading_card.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

enum BookLayout { cover, list, resume }

String shelfHeroTag(Book book, BookLayout layout) =>
    'shelf-${layout.name}-${book.id}';

SliverGridDelegateWithFixedCrossAxisCount shelfGridDelegate(
  BuildContext context,
  double width, {
  double gap = 16,
}) {
  final scaler = MediaQuery.textScalerOf(context);
  final target = math.max(Prefs().bookCoverWidth, scaler.scale(16) * 6);
  final columns = math.max(1, ((width + gap) / target).round());
  final coverWidth = (width - (columns - 1) * gap) / columns;
  final captionHeight = scaler.scale(16) * 2.8 + scaler.scale(14) * 1.5 + 14;
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: columns,
    mainAxisExtent: coverWidth * 1.5 + captionHeight,
    crossAxisSpacing: gap,
    mainAxisSpacing: 18,
  );
}

class BookItem extends ConsumerStatefulWidget {
  const BookItem({
    super.key,
    required this.book,
    this.layout = BookLayout.cover,
    this.draggable = false,
  });

  final Book book;
  final BookLayout layout;
  final bool draggable;

  @override
  ConsumerState<BookItem> createState() => _BookItemState();
}

class _BookItemState extends ConsumerState<BookItem> {
  bool _opening = false;

  Future<void> _open() async {
    if (_opening) return;
    setState(() => _opening = true);
    final book = widget.book;
    try {
      if (!File(book.fileFullPath).existsSync()) {
        if (book.isComic && !Prefs().syncComicFiles) {
          AnxToast.show(missingComicHint(ref, book, L10n.of(context)),
              duration: 4500);
          return;
        }
        final downloaded =
            await ref.read(syncProvider.notifier).downloadBook(book);
        if (!downloaded ||
            !mounted ||
            widget.book.id != book.id ||
            widget.book.filePath != book.filePath ||
            ModalRoute.of(context)?.isCurrent != true) {
          return;
        }
      }
      await pushToReadingPage(ref, context, book, heroTag: _heroTag);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  String get _heroTag => shelfHeroTag(widget.book, widget.layout);

  void _showActions() {
    final book = widget.book;
    final tag = _heroTag;
    showModalBottomSheet(
      context: context,
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (_) => BookBottomSheet(book: book, heroTag: tag),
    );
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final colors = Theme.of(context).colorScheme;
    final l10n = L10n.of(context);
    final canSync =
        Prefs().cloudSyncEnabled && (!book.isComic || Prefs().syncComicFiles);
    final directory = Prefs().cloudSyncEnabled
        ? ref.watch(syncStatusProvider.select((value) {
            final sync = value.isLoading ? null : value.asData?.value;
            final status = switch (sync) {
              final s? when s.downloading.contains(book.id) =>
                BookSyncStatusEnum.downloading,
              final s? when s.uploading.contains(book.id) =>
                BookSyncStatusEnum.uploading,
              final s? when !s.directoryKnown => BookSyncStatusEnum.checking,
              final s? when s.localOnly.contains(book.id) =>
                BookSyncStatusEnum.localOnly,
              final s? when s.remoteOnly.contains(book.id) =>
                BookSyncStatusEnum.remoteOnly,
              final s? when s.both.contains(book.id) => BookSyncStatusEnum.both,
              final s? when s.nonExistent.contains(book.id) =>
                BookSyncStatusEnum.nonExistent,
              _ => BookSyncStatusEnum.checking,
            };
            return (
              status: status,
              bytes: sync?.remoteDetails[book.id]?.bytes,
              unknown: value.hasError || sync?.directoryKnown == false,
              client: SyncClientFactory.currentClient,
            );
          }))
        : null;
    final download = canSync
        ? ref.watch(bookDownloadProvider(downloadKey(book, directory?.client)))
        : null;
    final failed = download?.issue != null;
    final message =
        download == null ? null : bookDownloadMessage(l10n, download);
    final comic =
        book.isComic ? ComicProgress.parse(book.lastReadPosition) : null;
    final comicInfo = comic == null
        ? null
        : comic.total == 0
            ? l10n.shelfComicUnread
            : widget.layout == BookLayout.cover
                ? l10n.shelfComicPage(comic.page)
                : l10n.shelfComicPages(comic.page, comic.total);
    final status = download != null && !failed
        ? BookSyncStatusEnum.downloading
        : directory?.status ?? BookSyncStatusEnum.checking;
    final isDownloading = status == BookSyncStatusEnum.downloading;
    final local = switch (status) {
      BookSyncStatusEnum.remoteOnly || BookSyncStatusEnum.nonExistent => false,
      BookSyncStatusEnum.checking
          when book.isComic || widget.layout == BookLayout.resume =>
        ref.watch(localBookFileProvider(book.fileFullPath)),
      _ => true,
    };
    final missing = book.isComic &&
        !local &&
        status != BookSyncStatusEnum.remoteOnly &&
        message == null;
    final percent = '${shelfPercent(book)}%';
    final format =
        p.extension(book.filePath).replaceFirst('.', '').toUpperCase();
    final author =
        [book.author, format].where((s) => s.isNotEmpty).join('  ·  ');
    String? savedLocation() {
      if (widget.layout == BookLayout.cover) return null;
      if (comicInfo != null) return comicInfo;
      if (book.isPdf) {
        final page = PdfLocator.decodePageCfi(book.lastReadPosition);
        return page == null ? null : '${l10n.readingPageCurrentPage} $page';
      }
      // A relocation refreshes the shelf before the reader is disposed. Only
      // persist labels on pause/exit, avoiding preference writes on every page.
      final current = ref.read(currentReadingProvider);
      if (current.book?.id == book.id &&
          current.book?.filePath == book.filePath &&
          current.cfi == book.lastReadPosition &&
          current.chapterTitle?.isNotEmpty == true) {
        return current.chapterTitle;
      }
      return LocalBookChapter.read(book);
    }

    final location = savedLocation();
    final artwork = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        boxShadow: Prefs().eInkMode
            ? null
            : [
                BoxShadow(
                    color: colors.shadow.withAlpha(40),
                    blurRadius: 9,
                    offset: const Offset(0, 4)),
              ],
      ),
      child: BookCover(book: book, radius: 5),
    );
    Widget cover = artwork;
    if (animateBookOpening(context)) {
      cover = Hero(tag: _heroTag, child: artwork);
      if (_opening && defaultTargetPlatform == TargetPlatform.android) {
        final transition = ModalRoute.of(context)?.secondaryAnimation;
        if (transition != null) {
          cover = ScaleTransition(
            scale: Tween(begin: 1.0, end: 1.06).animate(transition),
            child: cover,
          );
        }
      }
    }
    final title = Text(
      book.title,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
          fontSize: 16,
          height: 1.35,
          fontWeight: FontWeight.w600,
          color: colors.onSurface),
    );
    Widget detail(String value) => Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: 14, height: 1.4, color: colors.onSurfaceVariant),
        );
    final progress = Text(percent,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: widget.layout == BookLayout.list ? 14 : 12,
            height: 1.4,
            color: colors.primary,
            fontWeight: FontWeight.w500));
    final bytes = directory?.bytes;
    final explanation = missing && status == BookSyncStatusEnum.checking
        ? l10n.bookCardComicImport
        : message?.explanation ??
            switch (status) {
              BookSyncStatusEnum.localOnly => l10n.bookCardLocal,
              BookSyncStatusEnum.remoteOnly => [
                  l10n.bookCardCloud,
                  if (bytes != null && bytes > 0) indexSize(bytes),
                ].join(' '),
              BookSyncStatusEnum.both => l10n.bookCardBoth,
              BookSyncStatusEnum.nonExistent => l10n.bookCardAbsent,
              BookSyncStatusEnum.downloading =>
                l10n.bookSyncStatusDownloadingTitle,
              BookSyncStatusEnum.uploading => l10n.bookSyncStatusUploadingTitle,
              BookSyncStatusEnum.checking => directory?.unknown == true
                  ? l10n.syncDirectoryUnknown
                  : l10n.syncDirectoryLoading,
            };
    final syncIcon = canSync || missing
        ? BookSyncStatusIcon(
            syncStatus: missing ? BookSyncStatusEnum.nonExistent : status,
            explanation: explanation,
            onCover: widget.layout != BookLayout.list,
            failed: failed,
          )
        : null;
    final decoratedCover = syncIcon == null
        ? cover
        : Stack(fit: StackFit.expand, children: [
            cover,
            PositionedDirectional(end: 0, bottom: 0, child: syncIcon),
          ]);
    final label = missing ? l10n.bookCardComicMissing : message?.label;
    final transfer = label == null
        ? null
        : Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 14,
                height: 1.4,
                fontWeight: FontWeight.w500,
                color: failed || missing ? colors.error : colors.primary));

    Widget gridTile() => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: decoratedCover),
            const SizedBox(height: 8),
            SizedBox(
                height: MediaQuery.textScalerOf(context).scale(16) * 2.8,
                child: title),
            if (missing)
              Row(children: [
                Expanded(child: transfer!),
                const SizedBox(width: 3),
                progress,
              ])
            else if (transfer != null)
              transfer
            else if (comicInfo != null)
              detail(comicInfo)
            else
              Row(children: [
                Expanded(child: detail(book.author)),
                const SizedBox(width: 3),
                progress,
              ]),
          ],
        );

    Widget listTile() => LayoutBuilder(builder: (context, constraints) {
          final wide = constraints.maxWidth > 640;
          final narrow = constraints.maxWidth <
              MediaQuery.textScalerOf(context).scale(16) * 15;
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(children: [
              SizedBox(width: 52, height: 78, child: cover),
              const SizedBox(width: 14),
              Expanded(
                  flex: 4,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3,
                    children: [
                      title,
                      if (!wide && transfer != null)
                        transfer
                      else if (!wide && author.isNotEmpty)
                        detail(author),
                      if (!wide && location != null) detail(location),
                      if (narrow) progress,
                    ],
                  )),
              if (wide) ...[
                Expanded(flex: 3, child: detail(author)),
                Expanded(flex: 3, child: transfer ?? detail(location ?? '')),
              ],
              const SizedBox(width: 8),
              if (syncIcon != null) syncIcon,
              if (!narrow)
                SizedBox(
                    width: MediaQuery.textScalerOf(context).scale(14) * 4.4,
                    child: Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: progress)),
            ]),
          );
        });

    final resume = widget.layout == BookLayout.resume;
    return Material(
      color: resume ? colors.primaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(resume ? 20 : 6),
      clipBehavior: resume ? Clip.antiAlias : Clip.none,
      child: InkWell(
        onTap: isDownloading ? null : _open,
        onSecondaryTap: _showActions,
        onLongPress: widget.draggable ? null : _showActions,
        child: switch (widget.layout) {
          BookLayout.cover => gridTile(),
          BookLayout.list => listTile(),
          BookLayout.resume => ContinueReadingCard(
              cover: decoratedCover,
              title: book.title,
              detail: message != null || comicInfo != null
                  ? ''
                  : location ?? author,
              progress: message?.label ?? comicInfo ?? percent,
              comic: book.isComic,
              canDownload: !book.isComic || Prefs().syncComicFiles,
              missing: missing,
              downloading: isDownloading,
              local: local,
            ),
        },
      ),
    );
  }
}
