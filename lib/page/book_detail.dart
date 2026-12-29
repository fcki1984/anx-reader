import 'package:anx_reader/utils/toast/common.dart';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/service/sync/book_files.dart'
    show isConvertedTxt, syncFilePath;
import 'package:anx_reader/service/book.dart' show resetBookCover;
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/color/hash_color.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/color_picker_sheet.dart';
import 'package:anx_reader/widgets/common/tag_chip.dart';
import 'package:anx_reader/widgets/highlight_digit.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_rating_bar/flutter_rating_bar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

class BookDetail extends ConsumerStatefulWidget {
  const BookDetail({super.key, required this.book, this.heroTag});

  final Book book;
  final String? heroTag;

  @override
  ConsumerState<BookDetail> createState() => _BookDetailState();
}

class _BookDetailState extends ConsumerState<BookDetail> {
  late double rating;
  bool isEditing = false;
  bool _saving = false;
  late Book _book;
  bool _isCollapsed = false;
  late Future<bool> _convertedTxt;
  final TextEditingController _newTagController = TextEditingController();
  Color? _pendingTagColor;

  String get _bookFileFormat {
    final extension = path.extension(_book.filePath).replaceFirst('.', '');
    if (extension.isEmpty) {
      return '-';
    }
    return extension.toUpperCase();
  }

  @override
  void initState() {
    super.initState();
    rating = widget.book.rating;
    _book = widget.book;
    _convertedTxt = isConvertedTxt(_book);
  }

  @override
  void didUpdateWidget(BookDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.book.id != oldWidget.book.id) {
      _book = widget.book;
      _convertedTxt = isConvertedTxt(_book);
      rating = _book.rating;
      isEditing = false;
      _newTagController.clear();
      _pendingTagColor = null;
    }
  }

  @override
  void dispose() {
    _newTagController.dispose();
    super.dispose();
  }

  // Cover paths can be shared, including by a deleted row.
  Future<void> _discardUnusedCover(String candidate) async {
    if (candidate.isEmpty || candidate.endsWith('default_cover.png')) return;
    try {
      final relative = syncFilePath(candidate, 'cover');
      final inUse = await bookDao.querySingle(
        BookDao.table,
        columns: ['id'],
        mapper: (row) => row['id'],
        where: "replace(cover_path, char(92), '/') = ? COLLATE NOCASE",
        whereArgs: [relative],
      );
      if (inUse != null) return;
      final file = File(getBasePath(relative));
      if (await file.exists()) await file.delete();
    } catch (error) {
      AnxLog.warning('Cover cleanup failed (${error.runtimeType})');
    }
  }

  Future<void> _save(Book book, {File? cover, double? newRating}) async {
    if (_saving) return;
    setState(() => _saving = true);
    final oldCover = book.coverPath;
    final now = DateTime.now();
    final newCover = cover == null
        ? null
        : 'cover/${book.id}-${now.microsecondsSinceEpoch}.png';
    var committed = false;
    try {
      if (newCover != null) await cover!.copy(getBasePath(newCover));
      // A sync or an open reader may have changed progress in the meantime.
      final count = await bookDao.update(
        BookDao.table,
        {
          if (newCover != null)
            'cover_path': newCover
          else if (newRating != null)
            'rating': newRating
          else ...{
            'title': book.title,
            'author': book.author,
          },
        },
        where: [
          "id = ? AND is_deleted = 0 AND file_path = ?",
          "COALESCE(file_md5, '') = ?",
          if (newCover != null) "COALESCE(cover_path, '') = ?",
        ].join(' AND '),
        whereArgs: [
          book.id,
          book.filePath,
          book.md5 ?? '',
          if (newCover != null) oldCover,
        ],
      );
      if (count != 1) {
        if (mounted) AnxToast.show(L10n.of(context).topicChanged);
        return;
      }
      committed = true;
      if (newRating != null) {
        book.rating = newRating;
        if (mounted && identical(book, widget.book)) rating = newRating;
        // Ratings are included in the next sync, as before.
        return;
      }
      if (newCover != null) book.coverPath = newCover;
      if (mounted && identical(book, widget.book) && newCover == null) {
        isEditing = false;
      }
    } catch (error) {
      AnxLog.warning('Could not save book details (${error.runtimeType})');
      if (mounted) AnxToast.show(L10n.of(context).commonError);
      return;
    } finally {
      if (mounted) setState(() => _saving = false);
      if (newCover != null) {
        await _discardUnusedCover(committed ? oldCover : newCover);
      }
    }

    if (!mounted) return;
    await ref.read(bookListProvider.notifier).refresh();
    if (!mounted || !Prefs().cloudSyncEnabled || !Prefs().autoSync) return;
    await ref
        .read(syncProvider.notifier)
        .syncData(SyncDirection.both, ref, trigger: SyncTrigger.auto);
  }

  @override
  Widget build(BuildContext context) {
    final times = ref.watch(bookDetailTimesProvider(widget.book.id));
    final reduced = MediaQuery.disableAnimationsOf(context);
    final loading = reduced
        ? const Icon(Icons.hourglass_top)
        : const CircularProgressIndicator();
    final cover = BookCover(book: widget.book, height: 230, width: 160);
    Widget buildBackground() {
      var bg = ShaderMask(
        shaderCallback: (rect) {
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Theme.of(context).colorScheme.surface.withAlpha(200),
              Theme.of(context).colorScheme.surface.withAlpha(150),
              Theme.of(context).colorScheme.surface.withAlpha(10),
              // Colors.transparent,
            ],
          ).createShader(
            Rect.fromLTRB(0, 0, rect.width, rect.height),
          );
        },
        blendMode: BlendMode.dstATop,
        child: BookCover(
          book: _book,
          height: MediaQuery.of(context).size.height * 0.8,
          width: MediaQuery.of(context).size.width,
        ),
      );
      return RepaintBoundary(
          child: Transform.scale(
        scale: 1.1,
        child: ImageFiltered(
          imageFilter: ImageFilter.blur(sigmaX: 10.0, sigmaY: 10.0),
          child: bg,
        ),
      ));
    }

    Widget buildBookBaseDetail(double width) {
      TextStyle bookTitleStyle = TextStyle(
        fontSize: 24,
        fontFamily: 'SourceHanSerif',
        fontWeight: FontWeight.bold,
        color: Theme.of(context).textTheme.bodyLarge!.color,
      );
      TextStyle bookAuthorStyle = TextStyle(
        fontSize: 15,
        fontFamily: 'SourceHanSerif',
        color: Theme.of(context).textTheme.bodyLarge!.color,
      );
      double top = 60;

      return SizedBox(
        height: 280 + top,
        child: Stack(
          children: [
            // background card
            Positioned(
              left: 0,
              top: 150 + top,
              child: SizedBox(
                  height: 120,
                  width: width,
                  child: FilledContainer(
                    margin: const EdgeInsets.only(bottom: 3),
                    child: Row(
                      children: [
                        const Spacer(),
                        // progress ring
                        Stack(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(20),
                              width: 100,
                              height: 100,
                              child: CircularProgressIndicator(
                                value: widget.book.readingPercentage,
                                strokeWidth: 6,
                                backgroundColor: Colors.grey[400],
                                valueColor: AlwaysStoppedAnimation<Color>(
                                    Theme.of(context).colorScheme.primary),
                              ),
                            ),
                            Positioned.fill(
                              child: Center(
                                child: Text(
                                  "${shelfPercent(widget.book)}%",
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  )),
            ),
            // book cover
            Positioned(
              left: 20,
              top: 0 + top,
              child: GestureDetector(
                onTap: () async {
                  if (!isEditing || _saving) return;
                  final book = widget.book;
                  FilePickerResult? result;
                  try {
                    result = await FilePicker.platform.pickFiles(
                      type: FileType.image,
                      allowMultiple: false,
                    );
                  } catch (e) {
                    if (!context.mounted) return;
                    AnxToast.show(
                        L10n.of(context).filePickerFailed(e.toString()));
                    return;
                  }

                  final image = result?.files.single.path;
                  if (!mounted ||
                      !identical(book, widget.book) ||
                      image == null) {
                    return;
                  }
                  await _save(book, cover: File(image));
                },
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    boxShadow: reduced
                        ? null
                        : [
                            // Set the shadow
                            BoxShadow(
                              color: Colors.grey.withAlpha(128),
                              spreadRadius: 6,
                              blurRadius: 30,
                              offset: const Offset(0, 3),
                            ),
                          ],
                  ),
                  child: reduced
                      ? cover
                      : Hero(
                          tag: widget.heroTag ?? widget.book.coverFullPath,
                          child: cover,
                        ),
                ),
              ),
            ),
            // rating bar
            Positioned(
              left: 30,
              top: 240 + top,
              child: RatingBar.builder(
                initialRating: rating,
                ignoreGestures: _saving,
                minRating: 0,
                direction: Axis.horizontal,
                allowHalfRating: true,
                itemCount: 5,
                itemSize: 20,
                itemPadding: const EdgeInsets.symmetric(horizontal: 4.0),
                itemBuilder: (context, _) => const Icon(
                  Icons.star,
                  color: Colors.amber,
                ),
                onRatingUpdate: (value) => _save(widget.book, newRating: value),
              ),
            ),
            // book title and author
            Positioned(
              left: 190,
              top: 5 + top,
              child: SizedBox(
                width: width - 190,
                height: 140,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextFormField(
                        autofocus: true,
                        initialValue: widget.book.title,
                        enabled: isEditing,
                        style: bookTitleStyle,
                        maxLines: null,
                        minLines: 1,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          isCollapsed: true,
                        ),
                        onChanged: (value) {
                          widget.book.title = value.replaceAll('\n', ' ');
                        },
                      ),
                      const SizedBox(height: 5),
                      TextFormField(
                        initialValue: widget.book.author,
                        enabled: isEditing,
                        style: bookAuthorStyle,
                        maxLines: null,
                        minLines: 1,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          isCollapsed: true,
                        ),
                        onChanged: (value) {
                          widget.book.author = value;
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    Widget buildEditButton() {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: HintBanner(
              hintKey: HintKey.editBookDetails,
              margin: EdgeInsets.only(right: 10),
              child: Text(L10n.of(context).bookDetailEditHint),
            ),
          ),
          // const Spacer(),
          isEditing
              ? Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(
                    tooltip: L10n.of(context).bookDetailRestoreOriginalCover,
                    onPressed: _saving
                        ? null
                        : () async {
                            setState(() => _saving = true);
                            try {
                              final book = widget.book;
                              final windows = WindowsWebView.current;
                              if (windows != null &&
                                  !book.isComic &&
                                  !book.isPdf &&
                                  (!await windows.prepare(context) ||
                                      !mounted ||
                                      !identical(book, widget.book))) {
                                return;
                              }
                              final oldCover = book.coverPath;
                              await resetBookCover(book);
                              if (oldCover != book.coverPath) {
                                await _discardUnusedCover(oldCover);
                              }
                              if (!mounted) return;
                              await ref
                                  .read(bookListProvider.notifier)
                                  .refresh();
                            } catch (_) {
                              if (context.mounted) {
                                AnxToast.show(L10n.of(context).commonError);
                              }
                            } finally {
                              if (mounted) setState(() => _saving = false);
                            }
                          },
                    icon: const Icon(Icons.restore),
                  ),
                  OutlinedButton(
                    onPressed: _saving ? null : () => _save(widget.book),
                    child: Row(children: [
                      const Icon(Icons.save),
                      const SizedBox(width: 5),
                      Text(L10n.of(context).bookDetailSave),
                    ]),
                  ),
                ])
              : OutlinedButton(
                  child: Row(
                    children: [
                      const Icon(Icons.edit),
                      const SizedBox(width: 5),
                      Text(L10n.of(context).bookDetailEdit),
                    ],
                  ),
                  onPressed: () {
                    setState(() {
                      isEditing = true;
                    });
                  }),
        ],
      );
    }

    Widget buildBookStatistics() {
      Widget buildNthBooksItem() {
        TextStyle textStyle = const TextStyle(
          fontSize: 15,
          color: Colors.grey,
        );
        TextStyle digitStyle = const TextStyle(
          fontSize: 30,
          fontWeight: FontWeight.bold,
        );

        final l = L10n.of(context);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: ref.watch(bookDetailOrdinalProvider(widget.book.id)).when(
                loading: () => const SizedBox.shrink(),
                error: (_, __) => const Icon(Icons.error_outline),
                data: (ordinal) => ordinal == null
                    ? Text(l.bookshelfFilterNotStarted, style: textStyle)
                    : Tooltip(
                        message: l.bookDetailOrdinalHint,
                        child: highlightDigit(
                            context,
                            l.bookDetailNthBook(ordinal),
                            textStyle,
                            digitStyle),
                      ),
              ),
        );
      }

      Widget buildRankItem() {
        return Padding(
          padding: const EdgeInsets.only(left: 20, right: 20),
          child: RichText(
            text: TextSpan(
              children: [
                TextSpan(
                  text: rating.toString(),
                  style: TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.bold,
                    color: Theme.of(context).textTheme.bodyLarge!.color,
                  ),
                ),
                const TextSpan(
                  text: ' / 5',
                  style: TextStyle(
                    fontSize: 15,
                    color: Colors.grey,
                  ),
                ),
              ],
            ),
          ),
        );
      }

      Widget buildReadingTimeItem() {
        TextStyle digitStyle = TextStyle(
          fontSize: 30,
          fontWeight: FontWeight.bold,
          color: Theme.of(context).textTheme.bodyLarge!.color,
        );
        TextStyle textStyle = const TextStyle(
          fontSize: 15,
          color: Colors.grey,
        );
        return times.when(
          data: (rows) {
            final totalReadingTime =
                rows.fold<int>(0, (total, row) => total + row.readingTime);
            int hours = totalReadingTime ~/ 3600;
            int minutes = totalReadingTime % 3600 ~/ 60;
            return Padding(
              padding: const EdgeInsets.only(left: 20, right: 20),
              child: Row(
                children: [
                  highlightDigit(
                    context,
                    L10n.of(context).commonHours(hours),
                    textStyle,
                    digitStyle,
                  ),
                  highlightDigit(
                    context,
                    L10n.of(context).commonMinutes(minutes),
                    textStyle,
                    digitStyle,
                  ),
                ],
              ),
            );
          },
          error: (_, __) => const Icon(Icons.error_outline),
          loading: () => Padding(
            padding: const EdgeInsets.only(left: 20, right: 20),
            child: loading,
          ),
        );
      }

      VerticalDivider verticalDivider = const VerticalDivider(
        color: Colors.black12,
        thickness: 1,
        indent: 15,
        endIndent: 15,
      );

      return SizedBox(
        height: 130,
        width: MediaQuery.of(context).size.width,
        child: FilledContainer(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            scrollDirection: Axis.horizontal,
            children: [
              Row(
                children: [
                  buildNthBooksItem(),
                  verticalDivider,
                  buildRankItem(),
                  verticalDivider,
                  buildReadingTimeItem(),
                ],
              ),
            ],
          ),
        ),
      );
    }

    Widget buildTagEditor() {
      return FilledContainer(
        width: MediaQuery.of(context).size.width,
        margin: const EdgeInsets.symmetric(vertical: 10),
        padding: const EdgeInsets.all(12),
        child: AsyncSkeletonWrapper(
          asyncValue: ref.watch(bookTagEditorProvider(widget.book.id)),
          builder: (state, _) {
            final notifier =
                ref.read(bookTagEditorProvider(widget.book.id).notifier);
            Future<void> showTagEditDialog(Tag tag) async {
              await TagChip.showEditDialog(
                context: context,
                initialName: tag.name,
                initialColor: tag.color ?? hashColor(tag.name),
                onRename: (newName) async {
                  await ref
                      .read(tagListProvider.notifier)
                      .updateTag(tag.id, newName: newName);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
                onColorChange: (color) async {
                  await ref
                      .read(tagListProvider.notifier)
                      .updateTag(tag.id, color: color);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
                onDelete: () async {
                  final bookIds = await bookTagDao.fetchBookIdsForTag(tag.id);
                  if (!context.mounted) return;
                  final removeEverywhere = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      content: Text(
                          L10n.of(context).tagDeleteImpact(bookIds.length)),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: Text(L10n.of(context).commonCancel)),
                        TextButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: Text(L10n.of(context).commonDelete)),
                      ],
                    ),
                  );
                  if (removeEverywhere != true || !context.mounted) return;
                  await ref.read(tagListProvider.notifier).deleteTag(tag.id);
                  await notifier.detach(tag);
                  ref.read(bookListProvider.notifier).refresh();
                  ref.invalidate(bookTagEditorProvider(widget.book.id));
                },
              );
            }

            Future<void> toggle(Tag tag) async {
              final currentlySelected = state.isAttached(tag.id);
              if (currentlySelected) {
                await notifier.detach(tag);
              } else {
                await notifier.attachExisting(tag);
              }
              ref.read(bookListProvider.notifier).refresh();
            }

            final attachedTags =
                state.tags.where((t) => state.isAttached(t.id)).toList();

            if (!isEditing) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    L10n.of(context).tagsSectionTitle,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  attachedTags.isEmpty
                      ? Column(
                          children: [
                            HintBanner(
                              margin: const EdgeInsets.symmetric(vertical: 8),
                              hintKey: HintKey.addTags,
                              child: Text(L10n.of(context).tagsEditHint),
                            ),
                            Text(L10n.of(context).tagsEmptyHint),
                          ],
                        )
                      : Column(
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: attachedTags
                                  .map(
                                    (tag) => TagChip(
                                      label: tag.name,
                                      color: tag.color,
                                      selected: true,
                                      dense: true,
                                    ),
                                  )
                                  .toList(),
                            ),
                          ],
                        ),
                ],
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      L10n.of(context).tagsSectionTitle,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Expanded(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          Flexible(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 180),
                              child: TextField(
                                controller: _newTagController,
                                decoration: InputDecoration(
                                  hintText: L10n.of(context).tagNewPlaceholder,
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 8),
                                ),
                                onChanged: (_) {
                                  setState(() {
                                    final text = _newTagController.text.trim();
                                    _pendingTagColor =
                                        text.isEmpty ? null : hashColor(text);
                                  });
                                },
                                onSubmitted: (value) async {
                                  if (value.trim().isEmpty) return;
                                  final color = _pendingTagColor ??
                                      hashColor(value.trim());
                                  await notifier.createAndAttach(
                                    value.trim(),
                                    color: color,
                                  );
                                  ref.read(bookListProvider.notifier).refresh();
                                  _newTagController.clear();
                                  _pendingTagColor = null;
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Builder(builder: (context) {
                            final currentText = _newTagController.text.trim();
                            final defaultColor = _pendingTagColor ??
                                (currentText.isEmpty
                                    ? hashColor('tag')
                                    : hashColor(currentText));
                            return IconButton(
                              tooltip: L10n.of(context).tagColorTooltip,
                              icon: Icon(Icons.circle, color: defaultColor),
                              onPressed: currentText.isEmpty
                                  ? null
                                  : () async {
                                      final picked = await showRgbColorPicker(
                                        context: context,
                                        initialColor: defaultColor,
                                        allowAlpha: false,
                                      );
                                      if (picked != null) {
                                        setState(() {
                                          _pendingTagColor = picked;
                                        });
                                      }
                                    },
                            );
                          }),
                          const SizedBox(width: 4),
                          OutlinedButton(
                            onPressed: () async {
                              final value = _newTagController.text.trim();
                              if (value.isEmpty) return;
                              final color =
                                  _pendingTagColor ?? hashColor(value);
                              await notifier.createAndAttach(value,
                                  color: color);
                              ref.read(bookListProvider.notifier).refresh();
                              _newTagController.clear();
                              _pendingTagColor = null;
                              setState(() {});
                            },
                            child: Text(L10n.of(context).tagAddButton),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (state.tags.isNotEmpty)
                  HintBanner(
                    margin: const EdgeInsets.symmetric(vertical: 8),
                    hintKey: HintKey.editOrRemoveTags,
                    child: Text(L10n.of(context).tagsEditOrRemoveHint),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: state.tags
                      .map((tag) => TagChip(
                            label: tag.name,
                            color: tag.color,
                            selected: state.isAttached(tag.id),
                            onTap: () => toggle(tag),
                            onLongPress: () => showTagEditDialog(tag),
                            dense: false,
                          ))
                      .toList(),
                ),
              ],
            );
          },
        ),
      );
    }

    Widget buildMoreDetail() {
      Widget buildReadingDetail() {
        return times.when(
          data: (readingTimes) {
            return Column(
              children: List.generate(readingTimes.length, (index) {
                int totalReadingTime = readingTimes[index].readingTime;
                return Row(
                  children: [
                    Text(
                      readingTimes[index].dateOnly ??
                          readingTimes[index].date ??
                          '',
                      style: const TextStyle(
                        fontSize: 15,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      convertSeconds(totalReadingTime),
                      style: const TextStyle(
                        fontSize: 15,
                      ),
                    ),
                  ],
                );
              }),
            );
          },
          error: (_, __) => const Icon(Icons.error_outline),
          loading: () => loading,
        );
      }

      TextStyle textStyle = const TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.bold,
      );
      return SingleChildScrollView(
        child: SizedBox(
            // height: 500,
            width: MediaQuery.of(context).size.width,
            child: FilledContainer(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FutureBuilder<bool>(
                    future: _convertedTxt,
                    builder: (context, result) {
                      final l = L10n.of(context);
                      final format = result.data == true
                          ? l.importTxtConverted
                          : _bookFileFormat;
                      return Text('${l.bookDetailFileFormat}$format',
                          style: textStyle);
                    },
                  ),
                  Text(
                    '${L10n.of(context).bookDetailImportDate}${widget.book.createTime.toString().substring(0, 10)}',
                    style: textStyle,
                  ),
                  Text(
                    '${L10n.of(context).bookDetailLastReadDate}${shelfLastRead(widget.book)?.toLocal().toString().substring(0, 10) ?? '—'}',
                    style: textStyle,
                  ),
                  const Divider(),
                  SizedBox(
                    // height: 200,
                    child: buildReadingDetail(),
                  ),
                ],
              ),
            )),
      );
    }

    return Scaffold(
      // backgroundColor: Colors.transparent,
      body: NotificationListener<ScrollNotification>(
        onNotification: (ScrollNotification notification) {
          if (notification is ScrollUpdateNotification &&
              notification.depth == 0) {
            final collapsed = notification.metrics.pixels > 0;
            if (collapsed != _isCollapsed) {
              setState(() => _isCollapsed = collapsed);
            }
          }
          return false;
        },
        child: Stack(
          children: [
            if (!reduced) buildBackground(),
            CustomScrollView(
              slivers: [
                SliverAppBar(
                  expandedHeight: 0,
                  pinned: true,
                  stretch: true,
                  backgroundColor: _isCollapsed
                      ? Theme.of(context).colorScheme.surface.withAlpha(80)
                      : Colors.transparent,
                  title: AnimatedOpacity(
                    opacity: _isCollapsed ? 1.0 : 0.0,
                    duration: reduced
                        ? Duration.zero
                        : const Duration(milliseconds: 300),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        widget.book.title,
                        style: const TextStyle(fontSize: 16),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  centerTitle: true,
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        if (constraints.maxWidth > 600) {
                          return Row(
                            children: [
                              Expanded(
                                flex: 1,
                                child: Column(
                                  children: [
                                    buildBookBaseDetail(
                                        constraints.maxWidth / 2 - 20),
                                    buildTagEditor(),
                                    buildEditButton(),
                                    const SizedBox(height: 5),
                                    buildBookStatistics(),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 20),
                              Expanded(
                                flex: 1,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                      top: 20, bottom: 20),
                                  child: buildMoreDetail(),
                                ),
                              ),
                            ],
                          );
                        } else {
                          return Column(
                            children: [
                              buildBookBaseDetail(constraints.maxWidth),
                              buildTagEditor(),
                              buildEditButton(),
                              const SizedBox(height: 5),
                              buildBookStatistics(),
                              const SizedBox(height: 15),
                              buildMoreDetail(),
                            ],
                          );
                        }
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
