import 'package:anx_reader/utils/webView/library_webview.dart';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/service/kindle_import.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/service/book_replacement.dart';
import 'package:anx_reader/service/book_original.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/bookshelf/comic_group_dialog.dart';
import 'package:anx_reader/widgets/bookshelf/recently_deleted_page.dart';
import 'package:anx_reader/widgets/icon_and_text.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

class BookBottomSheet extends ConsumerWidget {
  const BookBottomSheet({
    super.key,
    required this.book,
    this.heroTag,
  });

  final Book book;
  final String? heroTag;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final animation = MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null;

    void handleDetail(BuildContext context) {
      Navigator.pop(context);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => BookDetail(book: book, heroTag: heroTag),
        ),
      );
    }

    String formatSize(int bytes) {
      if (bytes <= 0) return '0 B';
      const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
      var i = (log(bytes) / log(1024)).floor();
      return '${(bytes / pow(1024, i)).toStringAsFixed(2)} ${suffixes[i]}';
    }

    void handleUpload(BuildContext context) {
      final sync = ref.read(syncProvider.notifier);
      final client = SyncClientFactory.currentClient;
      Future<void> core() async {
        if (!context.mounted ||
            !identical(client, SyncClientFactory.currentClient)) {
          return;
        }
        await sync.releaseBook(book, confirmUpload: (bytes, target) async {
          if (!context.mounted) return false;
          return await showDialog<bool>(
                context: context,
                animationStyle: animation,
                builder: (context) => ReleaseUploadDialog(
                    title: book.title,
                    size: formatSize(bytes),
                    destination: target),
              ) ==
              true;
        });
      }

      if (Prefs().shouldShowHint(HintKey.releaseLocalSpace)) {
        showDialog<void>(
          context: context,
          animationStyle: animation,
          builder: (dialogContext) => AlertDialog(
            scrollable: true,
            title: Text(L10n.of(context).bookSyncStatusReleaseSpaceDialogTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(book.title,
                    style: Theme.of(context).textTheme.titleMedium),
                Text(formatSize(File(book.fileFullPath).statSync().size)),
                const SizedBox(height: 8),
                Text(L10n.of(context).bookSyncStatusReleaseSpaceDialogContent),
                Row(
                  children: [
                    StatefulBuilder(builder: (context, setState) {
                      return Checkbox(
                          value: !Prefs()
                              .shouldShowHint(HintKey.releaseLocalSpace),
                          onChanged: (value) {
                            value = !(value ?? false);
                            Prefs()
                                .setShowHint(HintKey.releaseLocalSpace, value);
                            setState(() {});
                          });
                    }),
                    Flexible(
                        child: Text(
                            L10n.of(context).bookSyncStatusDoNotShowAgain)),
                  ],
                )
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                },
                child: Text(L10n.of(context).commonCancel),
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  core();
                },
                child: Text(L10n.of(context).commonConfirm),
              ),
            ],
          ),
        );
      } else {
        core();
      }
    }

    Future<void> handleShare() async {
      await shareFile(
        title: '${book.title}.${book.filePath.split('.').last}',
        filePath: book.fileFullPath,
      );
    }

    Future<void> handleReplace(BuildContext context) async {
      FilePickerResult? result;
      try {
        result = await FilePicker.platform.pickFiles(
          type: FileType.any,
          allowMultiple: false,
        );
      } catch (e) {
        if (!context.mounted) return;
        AnxToast.show(L10n.of(context).filePickerFailed(e.toString()));
        return;
      }

      if (result == null || !context.mounted) return;
      PlatformFile newFile = result.files.first;
      String extension =
          p.extension(newFile.name).replaceAll('.', '').toLowerCase();
      if (extension == 'cbz' || !allowBookExtensions.contains(extension)) {
        AnxToast.show(
            L10n.of(context).bookBottomSheetUnsupportedFileFormat(extension));
        return;
      }

      final sourcePath = newFile.path;
      if (sourcePath == null) {
        AnxToast.show(L10n.of(context).filePickerFailed(newFile.name));
        return;
      }
      final source = File(sourcePath);
      final original = File(book.fileFullPath);
      final int newSize;
      final int? oldSize;
      final bool? sameFile;
      String? missingSourceMd5;
      final bool repairing;
      final int annotations;
      final bool keepOriginal;
      try {
        newSize = await source.length();
        oldSize = await original.exists() ? await original.length() : null;
        if (oldSize == null && needsBookOriginal(book, extension)) {
          missingSourceMd5 = await MD5Service.calculateFileMd5(source.path);
          if (missingSourceMd5 == null) throw const OriginalChanged();
          sameFile = missingSourceMd5 == book.md5?.toLowerCase();
        } else {
          sameFile = await sameReplacementFile(original, source);
        }
        repairing = oldSize == null && sameFile == true;
        annotations = await bookNoteDao.annotationCount(book.id);
        keepOriginal = await keepBookOnReplacement(book);
      } catch (e) {
        if (context.mounted) {
          AnxToast.show(
              L10n.of(context).bookBottomSheetReplaceFailed(e.toString()));
        }
        return;
      }
      if (!context.mounted) return;

      final confirm = await showDialog<bool>(
        context: context,
        animationStyle: animation,
        builder: (context) => AlertDialog(
          title: Text(repairing
              ? L10n.of(context).importImportNBooks(1)
              : L10n.of(context).bookBottomSheetReplaceFile),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(book.title, style: Theme.of(context).textTheme.titleMedium),
              Text(newFile.name, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 8),
              Text(L10n.of(context).bookBottomSheetOriginalFileSize(
                  "${p.extension(book.filePath).replaceFirst('.', '').toUpperCase()} · ${oldSize == null ? '—' : formatSize(oldSize)}")),
              Text(L10n.of(context).bookBottomSheetNewFileSize(
                  '${extension.toUpperCase()} · ${formatSize(newSize)}')),
              Text(switch (sameFile) {
                true => L10n.of(context).replaceSameFile,
                false => L10n.of(context).replaceDifferentFile,
                null => L10n.of(context).replaceUnknownFile,
              }),
              const SizedBox(height: 10),
              if (!repairing)
                Text(keepOriginal
                    ? L10n.of(context).bookBottomSheetReplaceAsCopy
                    : L10n.of(context).bookBottomSheetReplaceInPlace),
              Text(resetsReadingPosition(book, extension)
                  ? L10n.of(context).bookBottomSheetReplaceResetProgress
                  : L10n.of(context).bookBottomSheetReplaceKeepProgress),
              Text(L10n.of(context).replaceAnnotationCount(annotations)),
              if (!repairing && annotations > 0)
                Text(
                  L10n.of(context).bookBottomSheetReplaceWarning,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop(false);
              },
              child: Text(L10n.of(context).commonCancel),
            ),
            FilledButton(
              onPressed: () {
                Navigator.of(context).pop(true);
              },
              child: Text(repairing
                  ? L10n.of(context).commonConfirm
                  : keepOriginal
                      ? L10n.of(context).bookActionSaveEdition
                      : L10n.of(context).bookBottomSheetReplaceFile),
            ),
          ],
        ),
      );

      if (confirm != true || !context.mounted) return;

      final shelf = ref.read(bookListProvider.notifier);
      final sync = ref.read(syncProvider.notifier);
      try {
        await replaceBookFile(book, source, extension,
            keepOriginal: keepOriginal,
            missingSourceMd5: missingSourceMd5,
            syncBusy: () => sync.busyWithLibrary,
            editionTitle: L10n.of(context).bookBottomSheetReplaceEditionTitle);
      } catch (e) {
        if (context.mounted) {
          final l10n = L10n.of(context);
          AnxToast.show(l10n.bookBottomSheetReplaceFailed(switch (e) {
            DuplicateReplacement() => l10n.duplicateOf(e.title),
            ReplacementChanged() ||
            OriginalChanged() =>
              l10n.bookBottomSheetReplaceChanged,
            KindleImportError() ||
            WebView2Unavailable() =>
              importErrorMessage(l10n, source, e),
            _ => e.toString(),
          }));
        }
        return;
      }

      if (repairing && context.mounted) recordImportedOriginal(ref, book);
      await shelf.refresh();
      if (context.mounted) Navigator.pop(context);
      if (Prefs().cloudSyncEnabled && Prefs().autoSync) {
        await sync.syncData(SyncDirection.both, null);
      }
    }

    final local = File(book.fileFullPath).existsSync();
    final actions = [
      {
        "icon": Icons.folder_outlined,
        "text": book.isComic
            ? L10n.of(context).shelfComicFolder
            : L10n.of(context).shelfMoveToFolder,
        "onTap": () => showShelfGroups(context, ref, book),
      },
      if (local)
        {
          "icon": Icons.ios_share,
          "text": L10n.of(context).shareFile,
          "onTap": () => handleShare()
        },
      if (!book.isComic)
        {
          "icon": Icons.refresh,
          "text": L10n.of(context).bookBottomSheetReplaceFile,
          "onTap": () => handleReplace(context)
        },
      if (local &&
          Prefs().cloudSyncEnabled &&
          (!book.isComic || Prefs().syncComicFiles))
        {
          "icon": Icons.cloud_upload_outlined,
          "text": L10n.of(context).bookSyncStatusReleaseSpace,
          "onTap": () => handleUpload(context)
        },
      {
        "icon": Icons.more_vert,
        "text": L10n.of(context).notesPageDetail,
        "onTap": () => handleDetail(context)
      },
    ];

    return Container(
      padding: const EdgeInsets.all(20),
      height: 100,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          BookCover(book: book, width: 40),
          const SizedBox(width: 10),
          Expanded(
            child: SingleChildScrollView(
              child: Text(book.title,
                  style: Theme.of(context).textTheme.titleMedium),
            ),
          ),
          IconAndText(
            icon: const Icon(Icons.delete_outline),
            text: L10n.of(context).commonDelete,
            onTap: () => confirmBookDeletion(context, ref, book),
          ),
          PopupMenuButton(
              popUpAnimationStyle: animation,
              itemBuilder: (context) {
                return actions.map((action) {
                  return PopupMenuItem(
                      onTap: () {
                        (action["onTap"] as Function())();
                      },
                      child: Row(
                        children: [
                          Icon(action["icon"] as IconData),
                          const SizedBox(width: 8),
                          Expanded(child: Text(action["text"] as String)),
                        ],
                      ));
                }).toList();
              },
              child: IconAndText(
                icon: const Icon(Icons.more_vert),
                text: L10n.of(context).more,
              ))
        ],
      ),
    );
  }
}

class ReleaseUploadDialog extends StatelessWidget {
  const ReleaseUploadDialog({
    super.key,
    required this.title,
    required this.size,
    required this.destination,
  });
  final String title;
  final String size;
  final String destination;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    return AlertDialog(
      scrollable: true,
      title: Text(t.releaseUploadTitle),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          Text(size, style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 12),
          Text(t.releaseUploadMessage(destination)),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.commonCancel)),
        FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.releaseUploadConfirm)),
      ],
    );
  }
}
