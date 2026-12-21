import 'dart:async';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/service/comic/comic_import.dart';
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
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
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
import 'package:flutter/cupertino.dart';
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
    List<File> fileList, BuildContext context, WidgetRef ref) async {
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
      if (result.isDuplicate &&
          result.duplicateBook != null &&
          !needsLocalComic(result.duplicateBook)) {
        duplicateFiles.add(file);
        duplicateInfo[file.path] = result.duplicateBook!;
      } else {
        uniqueFiles.add(file);
      }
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
    missingFiles: missingFiles,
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
  Future<void> Function(File, WidgetRef, {String? digest}) importer =
      importBook,
}) {
  BuildContext context = navigatorKey.currentContext!;

  Widget bookItem(
    String filePath,
    Widget icon, {
    bool isDuplicate = false,
    String? duplicateTitle,
    String? errorMessage,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: icon,
            ),
            Expanded(
              child: Text(
                path.basename(filePath),
                style: TextStyle(
                  fontWeight: FontWeight.w300,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (path.extension(filePath).toLowerCase() == '.cbz')
              Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(L10n.of(context).shelfComics,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.primary))),
            if (errorMessage != null)
              IconButton(
                icon: const Icon(Icons.info_outline, size: 16),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: Text(L10n.of(context).commonError),
                      content: SelectableText(errorMessage),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(L10n.of(context).commonOk),
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
        if (isDuplicate && duplicateTitle != null)
          Padding(
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(
              L10n.of(context).duplicateOf(duplicateTitle),
              style: const TextStyle(
                fontSize: 12,
                color: Colors.grey,
              ),
            ),
          ),
        if (errorMessage != null)
          Padding(
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(
              'Error: ${errorMessage.length > 50 ? "${errorMessage.substring(0, 50)}..." : errorMessage}',
              style: const TextStyle(
                fontSize: 12,
                color: Colors.red,
              ),
            ),
          ),
      ],
    );
  }

  bool importing = false;
  bool skipDuplicates = true;
  // Keep the result across a shelf switch or an inherited theme rebuild.
  String currentHandlingFile = '';
  final errorFiles = <String>[];
  final errorMessages = <String, String>{};
  bool finished = false;

  return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return StatefulBuilder(builder: (context, setState) {
          return PopScope(
              canPop: !importing,
              child: AlertDialog(
                title: Text(
                    L10n.of(context).importNBooksSelected(fileList.length)),
                contentPadding: const EdgeInsets.all(16),
                content: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(L10n.of(context)
                          .importSupportTypes(allowBookExtensions.join(' / '))),

                      const SizedBox(height: 10),

                      // show unique files
                      for (var file in uniqueFiles)
                        file.path == currentHandlingFile
                            ? bookItem(
                                file.path,
                                Container(
                                  padding: const EdgeInsets.all(3),
                                  width: 20,
                                  height: 20,
                                  child: const CircularProgressIndicator(),
                                ))
                            : bookItem(
                                file.path,
                                errorFiles.contains(file.path)
                                    ? const Icon(Icons.error)
                                    : const Icon(Icons.done),
                                errorMessage: errorFiles.contains(file.path)
                                    ? errorMessages[file.path]
                                    : null,
                              ),

                      // show unsupported files
                      if (unsupportedFiles.isNotEmpty) ...[
                        Divider(),
                        SizedBox(height: 10),
                        Text(L10n.of(context)
                            .importNBooksNotSupport(unsupportedFiles.length))
                      ],
                      for (var file in unsupportedFiles)
                        bookItem(file.path, const Icon(Icons.error)),

                      if (missingFiles.isNotEmpty) ...[
                        const Divider(),
                        Text(L10n.of(context).md5MissingFiles),
                        for (final file in missingFiles)
                          bookItem(file.path, const Icon(Icons.error)),
                      ],

                      // show duplicate files
                      if (duplicateFiles.isNotEmpty) ...[
                        Divider(),
                        const SizedBox(height: 10),
                        Text(L10n.of(context).duplicateFile),
                      ],
                      for (var file in duplicateFiles)
                        if (skipDuplicates)
                          bookItem(
                            file.path,
                            const Icon(Icons.double_arrow_rounded),
                            isDuplicate: true,
                            duplicateTitle: duplicateInfo[file.path]?.title,
                          )
                        else
                          file.path == currentHandlingFile
                              ? bookItem(
                                  file.path,
                                  Container(
                                    padding: const EdgeInsets.all(3),
                                    width: 20,
                                    height: 20,
                                    child: const CircularProgressIndicator(),
                                  ),
                                  isDuplicate: true,
                                  duplicateTitle:
                                      duplicateInfo[file.path]?.title,
                                )
                              : bookItem(
                                  file.path,
                                  errorFiles.contains(file.path)
                                      ? const Icon(Icons.error)
                                      : const Icon(Icons.done),
                                  isDuplicate: true,
                                  duplicateTitle:
                                      duplicateInfo[file.path]?.title,
                                  errorMessage: errorFiles.contains(file.path)
                                      ? errorMessages[file.path]
                                      : null,
                                ),

                      // select skip duplicates
                      if (duplicateFiles.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Checkbox(
                              value: skipDuplicates,
                              onChanged: importing || finished
                                  ? null
                                  : (value) {
                                      setState(() {
                                        skipDuplicates = value ?? true;
                                      });
                                    },
                            ),
                            Expanded(
                              child: Text(L10n.of(context).skipDuplicateFiles),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                actions: [
                  if (!finished)
                    TextButton(
                      onPressed: importing
                          ? null
                          : () {
                              Navigator.pop(context);
                            },
                      child: Text(L10n.of(context).commonCancel),
                    ),
                  if (uniqueFiles.isNotEmpty ||
                      (duplicateFiles.isNotEmpty && !skipDuplicates))
                    TextButton(
                        onPressed: importing
                            ? null
                            : () async {
                                if (finished) {
                                  Navigator.of(context).pop();
                                  return;
                                }

                                setState(() => importing = true);
                                bool hasComic = false;
                                List<File> filesToImport = [...uniqueFiles];
                                if (!skipDuplicates) {
                                  filesToImport.addAll(duplicateFiles);
                                }

                                for (var file in filesToImport) {
                                  AnxToast.show(path.basename(file.path));
                                  setState(() {
                                    currentHandlingFile = file.path;
                                  });
                                  try {
                                    await importer(file, ref,
                                        digest: digests[file.path]);
                                    if (!context.mounted) return;
                                    hasComic = hasComic ||
                                        path
                                                .extension(file.path)
                                                .toLowerCase() ==
                                            '.cbz';
                                    setState(() {
                                      currentHandlingFile = '';
                                    });
                                  } catch (e) {
                                    if (!context.mounted) return;
                                    AnxLog.severe(
                                        'Book import failed (${e.runtimeType})');
                                    setState(() {
                                      currentHandlingFile = '';
                                      errorFiles.add(file.path);
                                      errorMessages[file.path] =
                                          e is FormatException &&
                                                  path
                                                          .extension(file.path)
                                                          .toLowerCase() ==
                                                      '.cbz'
                                              ? L10n.of(context).comicOpenError
                                              : e.toString();
                                    });
                                  }
                                }

                                if (!context.mounted) return;
                                setState(() {
                                  importing = false;
                                  finished = true;
                                });
                                if (errorFiles.isEmpty &&
                                    missingFiles.isEmpty &&
                                    unsupportedFiles.isEmpty &&
                                    (!skipDuplicates ||
                                        duplicateFiles.isEmpty)) {
                                  final route = ModalRoute.of(context)!;
                                  if (route.isCurrent) {
                                    Navigator.of(context).pop();
                                  } else {
                                    route.navigator?.removeRoute(route);
                                  }
                                }
                                if (hasComic) {
                                  ref
                                      .read(bookListProvider.notifier)
                                      .showComics();
                                } else if (filesToImport.length >
                                        errorFiles.length &&
                                    ref.read(comicsShelfProvider) == true) {
                                  ref
                                      .read(bookListProvider.notifier)
                                      .selectShelf(false);
                                }
                                ref.read(syncProvider.notifier).syncData(
                                    SyncDirection.upload, ref,
                                    trigger: SyncTrigger.auto);
                              },
                        child: Text(finished
                            ? L10n.of(context).commonOk
                            : L10n.of(context).importImportNBooks(uniqueFiles
                                    .length +
                                (skipDuplicates ? 0 : duplicateFiles.length) -
                                errorFiles.length))),
                ],
              ));
        });
      }).whenComplete(() => releaseImportCopies(fileList));
}

Future<void> importBook(File file, WidgetRef ref, {String? digest}) async {
  String? md5 = digest ?? await MD5Service.calculateFileMd5(file.path);

  final ext = path.extension(file.path).toLowerCase();
  if (ext == '.cbz') {
    if (md5 == null) throw const FormatException('Unreadable CBZ');
    await importComic(file, md5);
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
  if (!context.mounted || !ref.context.mounted || latest == null) return;
  book = latest;

  if (!File(book.fileFullPath).existsSync()) {
    if (book.isComic && !Prefs().syncComicFiles) {
      AnxToast.show(L10n.of(context).syncComicFilesDisabled);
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
        CupertinoPageRoute(
          builder: (context) => const IAPPage(),
        ),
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
      if (persisted && Prefs().webdavStatus) {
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
    final route = ReaderRoute<ReaderDestination>(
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
    resumeAtCfi = next.passage != null;
    heroTag = null;
  }
}

Future<void> resetBookCover(Book book) async {
  if (book.isComic) return resetComicCover(book);
  if (book.isPdf) {
    await PdfImportService.resetPdfBookCover(book);
    return;
  }
  File file = File(book.fileFullPath);
  if (await file.exists()) await getBookMetadata(file, book: book);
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

  await file.copy(filePath);

  if (coverBytes != null && coverBytes.isNotEmpty) {
    dbCoverPath = await saveCoverBytesToLocal(coverBytes, dbCoverPath);
  } else {
    dbCoverPath = await saveImageToLocal(cover, dbCoverPath);
  }
  if (md5 != null) {
    provideBook ??= await bookDao.getBookByMd5(md5);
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
      md5: md5,
      createTime: provideBook?.createTime ?? DateTime.now(),
      updateTime: DateTime.now());

  book.id = await bookDao.insertBook(book);
  AnxToast.show(L10n.of(navigatorKey.currentContext!).serviceImportSuccess);
}

Future<void> repairMissingCovers() async {
  try {
    for (final book in await bookDao.selectNotDeleteBooks()) {
      if (book.coverPath.isNotEmpty && await File(book.coverFullPath).exists())
        continue;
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
      webViewEnvironment: webViewEnvironment,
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
