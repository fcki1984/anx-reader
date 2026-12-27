import 'dart:async';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/service/book_original.dart';
import 'package:anx_reader/service/comic/comic_import.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/comic/comic_session.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/theme.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/kindle_import.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/pdf/pdf_import_service.dart';
import 'package:anx_reader/utils/webView/anx_headless_webview.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webView/gererate_url.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

import 'book_player/book_player_server.dart';

final allowBookExtensions = [
  "epub",
  "mobi",
  "azw3",
  "fb2",
  "txt",
  "pdf",
  "cbz"
];

/// Completes after the user closes the import dialog and working copies
/// have been released. Original files received from other apps are retained.
Future<void> importBookList(
    List<File> fileList, BuildContext context, WidgetRef ref,
    {List<String> unavailable = const []}) async {
  AnxLog.info('Books selected: ${fileList.length}');

  List<File> supportedFiles = fileList.where((file) {
    return allowBookExtensions
        .contains(file.path.split('.').last.toLowerCase());
  }).toList();

  List<File> unsupportedFiles = fileList.where((file) {
    return !allowBookExtensions
        .contains(file.path.split('.').last.toLowerCase());
  }).toList();

  final loading = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: Text(L10n.of(context).md5Calculating),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(L10n.of(context).md5Calculating),
        ],
      ),
    ),
  );

  final navigator = Navigator.of(context, rootNavigator: true);
  unawaited(navigator.push(loading));

  final duplicateFiles = <File>[];
  final uniqueFiles = <File>[];
  final missingFiles = <File>[];
  final duplicateInfo = <String, Book>{};
  final digests = <String, String>{};
  try {
    final filePaths = supportedFiles.map((f) => f.path).toList();
    final checkResults = await MD5Service.checkImportFiles(filePaths);

    for (int i = 0; i < supportedFiles.length; i++) {
      final file = supportedFiles[i];
      final result = checkResults[i];

      final digest = result.md5;
      if (digest != null) {
        digests[file.path] = digest;
      } else if (!await file.exists()) {
        missingFiles.add(file);
        continue;
      }
      final existing = result.duplicateBook;
      if (result.isDuplicate && existing != null) {
        duplicateInfo[file.path] = existing;
        final extension = path.extension(file.path).replaceFirst('.', '').toLowerCase();
        if (!needsBookOriginal(existing, extension)) {
          duplicateFiles.add(file);
          continue;
        }
      }
      uniqueFiles.add(file);
    }
  } catch (e) {
    AnxLog.severe('MD5 check failed (${e.runtimeType})');
    duplicateFiles.clear();
    missingFiles.clear();
    uniqueFiles
      ..clear()
      ..addAll(supportedFiles);
    duplicateInfo.clear();
    digests.clear();
  }

  // Another startup dialog may have been pushed during hashing. Never pop
  // that dialog or the shelf, including when Back already closed this one.
  final cancelled = !loading.isActive;
  if (!cancelled) navigator.removeRoute(loading);
  if (cancelled || !context.mounted || !ref.context.mounted) {
    await releaseImportCopies(fileList);
    return;
  }
  return showImportDialog(
    uniqueFiles,
    duplicateFiles,
    duplicateInfo,
    digests,
    unsupportedFiles,
    fileList,
    ref,
    missingFiles: [...missingFiles, ...unavailable.map(File.new)],
    selectedCount: fileList.length + unavailable.length,
    // Pin an existing edition across confirmation and retries. A deletion
    // or replacement while the dialog is open must not become a new import.
    importer: (file, ref, {digest}) => importBook(file, ref,
        digest: digest, existing: duplicateInfo[file.path]),
  );
}

Future<void> showImportDialog(
  List<File> uniqueFiles,
  List<File> duplicateFiles,
  Map<String, Book> duplicateInfo,
  Map<String, String> digests,
  List<File> unsupportedFiles,
  List<File> fileList,
  WidgetRef ref, {
  List<File> missingFiles = const [],
  int? selectedCount,
  Future<void> Function(File, WidgetRef, {String? digest}) importer =
      importBook,
}) {
  final context = navigatorKey.currentContext!;
  final l = L10n.of(context);
  final successful = <File>{};
  final errors = <File, String>{};
  bool importing = false;
  bool skipDuplicates = true;
  File? currentFile;
  bool finished = false;

  Widget bookItem(File file,
      {bool duplicate = false, bool unavailable = false}) {
    final extension = path.extension(file.path).toLowerCase();
    final duplicateTitle = duplicateInfo[file.path]?.title;
    final error = errors[file];
    final skip = duplicate && skipDuplicates;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            SizedBox.square(
              dimension: 24,
              child: currentFile == file
                  ? const Padding(
                      padding: EdgeInsets.all(3),
                      child: CircularProgressIndicator(),
                    )
                  : Icon(skip
                      ? Icons.double_arrow_rounded
                      : error != null || unavailable
                          ? Icons.error
                          : successful.contains(file)
                              ? Icons.done
                              : Icons.insert_drive_file_outlined),
            ),
            Expanded(
              child: Text(
                path.basename(file.path),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (extension == '.cbz')
              Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(l.shelfComics,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.primary))),
          ],
        ),
        if (extension == '.txt' && successful.contains(file))
          Padding(
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(l.importTxtConverted),
          ),
        if (duplicate && duplicateTitle != null)
          Padding(
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(l.duplicateOf(duplicateTitle),
                style: Theme.of(context).textTheme.bodySmall),
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(error,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
      ],
    );
  }

  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => StatefulBuilder(builder: (context, setState) {
      final selected = [...uniqueFiles, if (!skipDuplicates) ...duplicateFiles];

      Future<void> runImport() async {
        if (importing) return;
        // The working copies live until the dialog closes. Retry only the
        // previous failures, even if a shelf switch rebuilds the dialog.
        final pending = finished ? errors.keys.toList() : selected;
        setState(() => importing = true);
        final before = successful.length;
        bool hasComic = false;
        for (final file in pending) {
          setState(() {
            currentFile = file;
            errors.remove(file);
          });
          try {
            // A shared file may have changed since the first attempt.
            await importer(file, ref,
                digest: finished ? null : digests[file.path]);
            if (!context.mounted) return;
            successful.add(file);
            hasComic |= path.extension(file.path).toLowerCase() == '.cbz';
          } catch (e) {
            if (!context.mounted) return;
            AnxLog.severe('Book import failed (${e.runtimeType})');
            errors[file] = importErrorMessage(l, file, e);
          }
        }
        if (!context.mounted) return;
        setState(() {
          currentFile = null;
          importing = false;
          finished = true;
        });
        if (errors.isEmpty &&
            missingFiles.isEmpty &&
            unsupportedFiles.isEmpty &&
            (!skipDuplicates || duplicateFiles.isEmpty)) {
          // A per-file toast can intercept taps on Retry or Done.
          final route = ModalRoute.of(context)!;
          if (route.isCurrent) {
            AnxToast.show(l.importBatchResult(0, successful.length));
            Navigator.of(context).pop();
          } else {
            route.navigator?.removeRoute(route);
          }
        }
        if (successful.length == before || !ref.context.mounted) return;
        if (hasComic) {
          ref.read(bookListProvider.notifier).showComics();
        } else if (ref.read(comicsShelfProvider) == true) {
          ref.read(bookListProvider.notifier).selectShelf(false);
        }
        ref
            .read(syncProvider.notifier)
            .syncData(SyncDirection.upload, ref, trigger: SyncTrigger.auto);
      }

      return PopScope(
          canPop: !importing,
          child: AlertDialog(
            title: Text(finished && !importing
                ? l.importBatchResult(errors.length, successful.length)
                : l.importNBooksSelected(selectedCount ?? fileList.length)),
            contentPadding: const EdgeInsets.all(16),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!finished) ...[
                    Text(l.importSupportTypes(allowBookExtensions.join(' / '))),
                    Text(l.importKindleLimit),
                    const SizedBox(height: 10),
                  ],
                  for (final file in uniqueFiles) bookItem(file),
                  if (unsupportedFiles.isNotEmpty) ...[
                    const Divider(),
                    Text(l.importNBooksNotSupport(unsupportedFiles.length)),
                    for (final file in unsupportedFiles)
                      bookItem(file, unavailable: true),
                  ],
                  if (missingFiles.isNotEmpty) ...[
                    const Divider(),
                    Text(l.md5MissingFiles),
                    for (final file in missingFiles)
                      bookItem(file, unavailable: true),
                  ],
                  if (duplicateFiles.isNotEmpty) ...[
                    const Divider(),
                    Text(l.duplicateFile),
                    Text(l.importDuplicateHint),
                    for (final file in duplicateFiles)
                      bookItem(file, duplicate: true),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Checkbox(
                          value: skipDuplicates,
                          onChanged: importing || finished
                              ? null
                              : (value) => setState(
                                  () => skipDuplicates = value ?? true),
                        ),
                        Expanded(child: Text(l.skipDuplicateFiles)),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (finished && errors.isNotEmpty)
                TextButton(
                  onPressed: importing ? null : runImport,
                  child: Text(l.importRetryFailed),
                ),
              TextButton(
                onPressed: importing ? null : () => Navigator.pop(context),
                child: Text(finished ? l.commonOk : l.commonCancel),
              ),
              if (!finished && selected.isNotEmpty)
                TextButton(
                  onPressed: importing ? null : runImport,
                  child: Text(l.importImportNBooks(selected.length)),
                ),
            ],
          ));
    }),
  ).whenComplete(() => releaseImportCopies(fileList));
}

String importErrorMessage(L10n l, File file, Object error) {
  if (error is OriginalChanged) return l.bookCardChanged;
  if (error is KindleImportError) return error.message(l);
  if (error is WebView2Unavailable) return error.message(l);
  if (error is FormatException &&
      path.extension(file.path).toLowerCase() == '.cbz') {
    return l.comicOpenError;
  }
  return l.importReadFailed;
}

void recordImportedOriginal(WidgetRef ref, Book book) {
  ref.invalidate(localBookFileProvider(book.fileFullPath));
  if (ref.exists(syncStatusProvider)) {
    ref.read(syncStatusProvider.notifier).recordLocalBook(book);
  }
  final key = downloadKey(book, SyncClientFactory.currentClient);
  final download = bookDownloadProvider(key);
  if (ref.exists(download) && ref.read(download)?.issue != null) {
    ref.invalidate(download);
  }
}

Future<void> importBook(File file, WidgetRef ref,
    {String? digest, Book? existing}) async {
  final md5 = existing?.md5 ??
      digest ??
      await MD5Service.calculateFileMd5(file.path);
  final ext = path.extension(file.path).toLowerCase();
  if (md5 != null) existing ??= await bookDao.getBookByMd5(md5);
  if (existing != null && !existing.isDeleted) {
    // Opting in to duplicates must not regenerate an existing custom cover,
    // change the original path, or overwrite a download that just finished.
    if (!File(existing.fileFullPath).existsSync()) {
      await restoreBookOriginal(existing, file, ext.replaceFirst('.', ''));
    }
    if (!ref.context.mounted) return;
    recordImportedOriginal(ref, existing);
    await ref.read(bookListProvider.notifier).refresh();
    return;
  }
  if (ext == '.cbz') {
    if (md5 == null) throw const FormatException('Unreadable CBZ');
    final book = await importComic(file, md5);
    if (!ref.context.mounted) return;
    recordImportedOriginal(ref, book);
    await ref.read(bookListProvider.notifier).refresh();
    return;
  }
  if (ext == '.txt') {
    final tempFile = await convertFromTxt(file);
    try {
      await getBookMetadata(tempFile, md5: md5);
    } finally {
      if (await tempFile.exists()) await tempFile.delete();
    }
    await ref.read(bookListProvider.notifier).refresh();
    return;
  }

  if (ext == '.pdf') {
    final importData = await PdfImportService.extractImportData(file);
    await saveBook(
      file,
      importData.title,
      importData.author,
      '',
      md5,
      '',
      coverBytes: importData.coverBytes,
    );
    ref.read(bookListProvider.notifier).refresh();
    return;
  }

  await getBookMetadata(file, md5: md5);
  ref.read(bookListProvider.notifier).refresh();
}

// Notes, recent reads and search results can outlive a sync or a replacement.
// Check the identity before attempting even a missing-file download.
Future<Book?> _currentEdition(Book book, BuildContext context) async {
  final origin = ModalRoute.of(context);
  final latest = book.isDeleted
      ? null
      : await bookDao.querySingle(
          BookDao.table,
          mapper: Book.fromDb,
          where: 'id = ?',
          whereArgs: [book.id],
        );
  if (!context.mounted || origin?.isCurrent == false) return null;
  if (latest == null || latest.isDeleted) {
    AnxToast.show(L10n.of(context).bookDeleted);
    return null;
  }
  if (latest.filePath != book.filePath ||
      (book.md5?.isNotEmpty == true &&
          latest.md5?.isNotEmpty == true &&
          latest.md5 != book.md5)) {
    AnxToast.show(L10n.of(context).topicChanged);
    return null;
  }
  return latest;
}

String missingComicHint(WidgetRef ref, Book book, L10n l10n) {
  if (Prefs().cloudSyncEnabled) {
    final directory = ref.read(syncStatusProvider).asData?.value;
    if (directory != null && directory.directoryKnown) {
      if (directory.nonExistent.contains(book.id)) return l10n.bookCardAbsent;
      if (directory.remoteOnly.contains(book.id)) {
        return l10n.syncComicFilesDisabled;
      }
    }
  }
  return l10n.bookCardComicImport;
}

Future<void> pushToReadingPage(
  WidgetRef ref,
  BuildContext context,
  Book book, {
  String? cfi,
  bool resumeAtCfi = false,
  String? targetText,
  String? heroTag,
}) async {
  final origin = ModalRoute.of(context);
  final latest = await _currentEdition(book, context);
  if (!context.mounted || !ref.context.mounted || latest == null || origin?.isCurrent == false) return;
  book = latest;
  final windows = WindowsWebView.current;
  if (windows != null && !book.isComic && !book.isPdf && windows.ready == null) {
    if (!await windows.prepare(context) ||
        !context.mounted ||
        !ref.context.mounted ||
        origin?.isCurrent == false) {
      return;
    }
    // The book may have changed while waiting for WebView2 or a retry.
    final current = await _currentEdition(book, context);
    if (!context.mounted ||
        !ref.context.mounted ||
        current == null ||
        windows.ready == null ||
        origin?.isCurrent == false) {
      return;
    }
    book = current;
  }

  if (!File(book.fileFullPath).existsSync()) {
    if (book.isComic && !Prefs().syncComicFiles) {
      AnxToast.show(missingComicHint(ref, book, L10n.of(context)),
          duration: 4500);
      return;
    }
    final downloaded = await ref.read(syncProvider.notifier).downloadBook(book);
    if (!downloaded ||
        !context.mounted ||
        !ref.context.mounted ||
        origin?.isCurrent == false) {
      return;
    }
    // Keep the requested passage, but use the latest progress for Continue.
    final current = await _currentEdition(book, context);
    if (!context.mounted ||
        !ref.context.mounted ||
        current == null ||
        origin?.isCurrent == false ||
        !File(current.fileFullPath).existsSync()) {
      return;
    }
    book = current;
  }

  if (EnvVar.enableInAppPurchase) {
    final iapAsync = ref.read(iapProvider);
    final isFeatureAvailable = iapAsync.maybeWhen(
      data: (state) => state.isFeatureAvailable,
      orElse: () => ref.read(iapProvider.notifier).cachedFeatureAvailable(),
    );

    if (!isFeatureAvailable) {
      Navigator.of(context).push(
        settingsRoute(const IAPPage(), context: context),
      );
      return;
    }
  }
  if (book.isComic) {
    final shelf = ref.read(bookListProvider.notifier);
    final reading = ref.read(currentReadingProvider.notifier);
    final session = ComicSession(book);
    reading.start(CurrentReadingState(book: book, cfi: book.lastReadPosition));
    try {
      await Navigator.of(context, rootNavigator: true).push(ReaderRoute<void>(
          paper: const Color(0xff121715),
          cover: heroTag != null && animateBookOpening(context)
              ? Hero(
                  tag: heroTag,
                  child: Material(
                      type: MaterialType.transparency,
                      child: BookCover(book: book)))
              : null,
          builder: (_) => ComicReadingPage(
              book: book,
              initialPage: session.initial.page,
              initialFraction: session.initial.fraction,
              onProgress: session.onProgress)));
    } finally {
      reading.finish();
      final persisted = await session.finish();
      if (context.mounted) await shelf.refresh();
      if (persisted && Prefs().cloudSyncEnabled) {
        unawaited(Sync()
            .syncData(SyncDirection.upload, null, trigger: SyncTrigger.auto));
      }
    }
    return;
  }
  final chat = ref.read(aiChatProvider.notifier);
  final currentReading = ref.read(currentReadingProvider.notifier);
  final chapterContentBridge = ref.read(chapterContentBridgeProvider.notifier);
  final tocSearch = ref.read(tocSearchProvider.notifier);
  final animate = heroTag != null && animateBookOpening(context);
  final initialThemes = await themeDao.selectThemes();
  if (!context.mounted || !ref.context.mounted || origin?.isCurrent == false) {
    return;
  }

  while (true) {
    chat.clear();
    final paper = Prefs().effectiveReadTheme(
        Theme.of(navigatorKey.currentContext!).brightness == Brightness.dark,
        initialThemes);
    final route = ReaderRoute<ReaderDestination>(
        paper: Color(
                int.tryParse(paper.backgroundColor, radix: 16) ?? 0xFFFBFBF3),
        cover: animate && heroTag != null
            ? Hero(
                tag: heroTag,
                child: Material(
                    type: MaterialType.transparency,
                    child: BookCover(book: book)))
            : null,
        builder: (c) => book.isPdf
            ? PdfReadingPage(
                book: book,
                cfi: cfi,
                resumeAtCfi: resumeAtCfi,
                targetText: targetText,
                initialThemes: initialThemes)
            : ReadingPage(
                key: readingPageKey,
                book: book,
                cfi: cfi,
                resumeAtCfi: resumeAtCfi,
                targetText: targetText,
                initialThemes: initialThemes));
    currentReading.start(CurrentReadingState(book: book, cfi: cfi),
        resumeCitation: route.resumeCitation);
    final next = await Navigator.push(navigatorKey.currentContext!, route);
    currentReading.finish();
    chapterContentBridge.state = null;
    tocSearch.clear();
    if (next == null) return;
    // The reference was explicitly promoted. Wait for the old platform view
    // and its reader key to detach before starting a new reading session.
    await route.completed;
    final destination = navigatorKey.currentContext;
    if (destination == null || !destination.mounted) return;
    final current = await _currentEdition(next.book, destination);
    if (current == null || !destination.mounted) return;
    // A reference pane has an explicit handoff position. Citations retain
    // the latest library progress until the quoted text is verified.
    book = next.passage == null
        ? current.copyWith(
            lastReadPosition: next.book.lastReadPosition,
            readingPercentage: next.book.readingPercentage)
        : current;
    cfi = next.passage?.locator;
    targetText = next.passage?.text;
    // A promoted comparison pane also carries an explicit reading position.
    resumeAtCfi = true;
    heroTag = null;
  }
}

Future<void> resetBookCover(Book book) async {
  final file = File(book.fileFullPath);
  if (!await file.exists()) throw const FileSystemException('Book unavailable');
  final base =
      'cover/restore-${book.id}-${DateTime.now().microsecondsSinceEpoch}';
  final previous = book.coverPath;
  final saved = book.isComic || book.isPdf
      ? await trySaveCoverBytesToLocal(
          book.isComic
              ? await ComicArchive.cover(file.path)
              : await PdfImportService.renderCoverBytes(file.path),
          base)
      : await saveImageToLocal(await extractBookCover(file), base);
  if (saved == null ||
      saved == base ||
      !await File(getBasePath(saved)).exists()) {
    throw const FormatException('Could not restore book cover');
  }
  try {
    final changed = await bookDao.update(BookDao.table, {'cover_path': saved},
        where:
            "id = ? AND file_path = ? AND COALESCE(file_md5, '') = ? AND COALESCE(cover_path, '') = ? AND is_deleted = 0",
        whereArgs: [book.id, book.filePath, book.md5 ?? '', previous]);
    if (changed != 1) throw StateError('Book changed while restoring cover');
    book.coverPath = saved;
  } catch (_) {
    final orphan = File(getBasePath(saved));
    if (await orphan.exists()) await orphan.delete();
    rethrow;
  }
}

Future<void> saveBook(
  File file,
  String title,
  String author,
  String description,
  String? md5,
  String cover, {
  Book? provideBook,
  Uint8List? coverBytes,
}) async {
  // Extract original filename (without extension)
  final fileNameWithoutExt = path.basenameWithoutExtension(file.path);

  // Use original filename if title is invalid
  final effectiveTitle =
      (title == 'Unknown' || title.trim().isEmpty) ? fileNameWithoutExt : title;

  final newBookName =
      '${effectiveTitle.length > 20 ? effectiveTitle.substring(0, 20) : effectiveTitle}-${DateTime.now().millisecondsSinceEpoch}'
          // Strip characters that some WebDAV servers (e.g. Jianguoyun) reject (#989)
          .replaceAll(RegExp(r'[<>:"/\\|?*#%&@$^+=\[\]{}`~;!]'), '_')
          .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
          .trim();

  final extension = file.path.split('.').last;

  final dbFilePath = 'file/$newBookName.$extension';
  final filePath = getBasePath(dbFilePath);
  String? dbCoverPath = 'cover/$newBookName';
  // final coverPath = getBasePath(dbCoverPath);

  if (md5 != null && provideBook == null) {
    provideBook = await bookDao.getBookByMd5(md5);
    // Another import or a sync completed during metadata extraction.
    if (provideBook != null && !provideBook.isDeleted) {
      throw const OriginalChanged();
    }
  }
  await file.copy(filePath);

  if (coverBytes != null && coverBytes.isNotEmpty) {
    dbCoverPath = await saveCoverBytesToLocal(coverBytes, dbCoverPath);
  } else {
    dbCoverPath = await saveImageToLocal(cover, dbCoverPath);
  }

  Book book = Book(
      id: provideBook != null ? provideBook.id : -1,
      title: provideBook?.title ?? effectiveTitle,
      coverPath: dbCoverPath,
      filePath: dbFilePath,
      lastReadPosition: provideBook?.lastReadPosition ?? '',
      readingPercentage: provideBook?.readingPercentage ?? 0,
      author: provideBook?.author ?? author,
      isDeleted: false,
      rating: provideBook?.rating ?? 0.0,
      groupId: provideBook?.groupId ?? 0,
      description: provideBook?.description,
      md5: md5,
      createTime: provideBook?.createTime ?? DateTime.now(),
      updateTime: DateTime.now());

  book.id = await bookDao.insertBook(book);
}

Future<void> repairMissingCovers() async {
  try {
    final windows = WindowsWebView.current;
    for (final book in await bookDao.selectNotDeleteBooks()) {
      // A failed startup should not retry once per book or prevent native
      // PDF and comic cover repair.
      if (windows != null && !windows.active) return;
      if (windows != null && windows.ready == null && !book.isPdf && !book.isComic) {
        continue;
      }
      if (book.coverPath.isNotEmpty && await File(book.coverFullPath).exists()) {
        continue;
      }
      if (!await File(book.fileFullPath).exists()) continue;
      try {
        await resetBookCover(book);
      } catch (e) {
        AnxLog.warning(
            'Missing cover could not be restored (${e.runtimeType})');
      }
    }
  } catch (e) {
    AnxLog.warning('Cover check failed (${e.runtimeType})');
  }
}

Future<void> updateMissingCover(Book book, String data) async {
  if (data.isEmpty) return;
  final name =
      'cover/repair-${book.id}-${DateTime.now().microsecondsSinceEpoch}';
  final saved = await saveImageToLocal(data, name);
  if (saved == name) return;
  final changed = await bookDao.update('tb_books', {'cover_path': saved},
      where:
          "id=? AND file_path=? AND COALESCE(cover_path,'')=? AND is_deleted=0",
      whereArgs: [book.id, book.filePath, book.coverPath]);
  if (changed == 0) await File(getBasePath(saved)).delete();
}

Future<void> getBookMetadata(File file,
    {Book? book,
    String? md5,
    bool validateOnly = false,
    AnxHeadlessWebView Function(AnxHeadlessWebView)? wrapForTest}) async {
  final ext = path.extension(file.path).toLowerCase();
  if (ext == '.mobi' || ext == '.azw3') await checkKindleFile(file);
  final registered = Server().registerBookFile(file.path);
  AnxHeadlessWebView? webview;
  try {
    final metadata = Completer<Map<String, dynamic>>();
    void fail() {
      if (!metadata.isCompleted)
        metadata
            .completeError(const FormatException('Cannot read book metadata'));
    }

    final view = AnxHeadlessWebView(
      initialUrl: generateUrl(registered.url, '',
          importing: true, fontName: 'book', fontPath: 'book'),
      onLoadStop: (controller, url) async {
        controller.addJavaScriptHandler(
            handlerName: 'onMetadata',
            callback: (args) {
              if (metadata.isCompleted) return;
              if (args.isEmpty || args.first is! Map) {
                fail();
                return;
              }
              metadata.complete(Map<String, dynamic>.from(args.first));
            });
      },
      onLoadError: (_, __, ___, ____) => fail(),
      onConsoleMessage: (_, __, {required isError}) {
        if (isError) fail();
      },
    );
    webview = wrapForTest?.call(view) ?? view;
    final result = await Future.wait<dynamic>([metadata.future, webview.run()],
            eagerError: true)
        .timeout(const Duration(seconds: 30));
    final data = result.first as Map<String, dynamic>;
    if (validateOnly) return;
    final cover = data['cover'] as String? ?? '';
    if (book != null) {
      await updateMissingCover(book, cover);
      return;
    }
    final author = data['author'];
    await saveBook(
        file,
        data['title'] ?? 'Unknown',
        author is String
            ? author
            : author is List
                ? author.map((a) => a is Map ? a['name'] : a).join(', ')
                : 'Unknown',
        data['description'] ?? '',
        md5,
        cover);
  } finally {
    Server().unregisterBookHandle(registered.handle);
    await webview?.dispose();
  }
}

Future<String> extractBookCover(File file) async {
  final registered = Server().registerBookFile(file.path);
  AnxHeadlessWebView? webview;
  try {
    final metadata = Completer<Map<String, dynamic>>();
    void fail() {
      if (!metadata.isCompleted) {
        metadata.completeError(const FormatException('Cannot read book cover'));
      }
    }

    webview = AnxHeadlessWebView(
      initialUrl: generateUrl(registered.url, '',
          importing: true, fontName: 'book', fontPath: 'book'),
      onLoadStop: (controller, url) async {
        controller.addJavaScriptHandler(
            handlerName: 'onMetadata',
            callback: (args) {
              if (metadata.isCompleted) return;
              if (args.isEmpty || args.first is! Map) {
                fail();
                return;
              }
              metadata.complete(Map<String, dynamic>.from(args.first));
            });
      },
      onLoadError: (_, __, ___, ____) => fail(),
      onConsoleMessage: (_, __, {required isError}) {
        if (isError) fail();
      },
    );
    final result = await Future.wait<dynamic>([metadata.future, webview.run()],
            eagerError: true)
        .timeout(const Duration(seconds: 30));
    return (result.first as Map<String, dynamic>)['cover'] as String? ?? '';
  } finally {
    Server().unregisterBookHandle(registered.handle);
    await webview?.dispose();
  }
}
