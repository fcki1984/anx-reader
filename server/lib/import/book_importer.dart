import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/epub.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml_events.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/book_text_extractor.dart';
import '../storage/comic_archive.dart';
import '../storage/epub_metadata.dart';
import '../storage/pdf_tools.dart';

class ImportTargetChanged extends FormatException {
  const ImportTargetChanged.book()
      : code = 'book_changed',
        super('Book changed');
  const ImportTargetChanged.folder()
      : code = 'group_changed',
        super('Folder no longer exists');
  final String code;
}

/// The web uploader and the operator's single-file importer must create
/// interchangeable records. The displayed title is never a cache filename.
class BookImporter {
  BookImporter(this.db, this.store, this.comics);
  final CloudDatabase db;
  final BlobStore store;
  final ComicArchiveService comics;

  // TXT conversion expands the input and creates random EPUB identifiers.
  // Serialize conversions after receiving the body, keeping the HTTP loop
  // free and rechecking the library after any concurrent import commits.
  Future<void> _converting = Future.value();

  static Future<File> _convert(Uint8List bytes, String name, String tmpRoot) =>
      Isolate.run(() => convertBookText(bytes, name, Directory(tmpRoot)));

  // Check before promotion, away from the HTTP loop. A failed import must
  // leave neither a book nor an unregistered copy of the rejected file.
  static Future<void> validateDocument(File file, String ext,
          {bool edition = false}) =>
      Isolate.run(() async {
        try {
          switch (ext) {
            case '.md':
            case '.markdown':
              // Foliate and the index both read the original UTF-8 bytes.
              // Validate the entire stream without holding a second copy.
              var hasText = false;
              await for (final part
                  in file.openRead().transform(utf8.decoder)) {
                if (part.contains('\x00')) throw const FormatException();
                hasText = hasText || part.trim().isNotEmpty;
              }
              if (!hasText) throw const FormatException();
            case '.mobi':
            case '.azw3':
              BookTextExtractor.validateMobi(file);
            case '.fb2':
            case '.fb2.zip':
              _validateFb2(file, ext == '.fb2.zip', edition);
            case '.epub':
            case '.cbz':
            case '.pdf':
              _validateHeader(file, ext);
            default:
              throw const FormatException('Unsupported book format');
          }
        } on FileSystemException {
          rethrow;
        } catch (_) {
          throw FormatException('Invalid $ext document');
        }
      });

  static void _validateHeader(File file, String ext) {
    final input = file.openSync();
    try {
      // PDF.js tolerates leading bytes. Neither a working cover nor an
      // openable first page is required for the original to be saved.
      if (ext == '.pdf') {
        if (String.fromCharCodes(input.readSync(1024 + 5)).contains('%PDF-')) {
          return;
        }
      } else {
        if (String.fromCharCodes(input.readSync(4)) == 'PK\x03\x04') return;
        // A comic ZIP can have a preamble. Let the reader decide that case.
        if (ext == '.cbz') {
          ComicArchiveService()
              .listPages(filePath: file.path, cacheKey: file.path);
          return;
        }
      }
      throw const FormatException();
    } finally {
      input.closeSync();
    }
  }

  static void _validateFb2(File file, bool zipped, bool edition) {
    // Edition previews already require a complete document up to 128 MiB.
    // Regular imports can be much larger, e.g. embedded image collections.
    // Avoid expanding those into memory just to decide whether to save them.
    final limit = (edition ? 128 : 4) << 20;
    late final Uint8List bytes;
    var partial = false;
    if (zipped) {
      final input = InputFileStream(file.path);
      try {
        final entries = ZipDecoder().decodeStream(input).files;
        // Match Foliate, including its legacy first-entry fallback.
        final entry = entries.firstWhere(
            (f) => f.isFile && f.name.toLowerCase().endsWith('.fb2'),
            orElse: () => entries.first);
        if (!entry.isFile || entry.size <= 0) throw const FormatException();
        if (entry.size > limit) {
          if (edition) throw const FormatException();
          return;
        }
        bytes = entry.content;
      } finally {
        input.closeSync();
      }
    } else {
      final input = file.openSync();
      try {
        final size = input.lengthSync();
        partial = size > limit;
        if (partial && edition) throw const FormatException();
        bytes = input.readSync(partial ? limit : size);
      } finally {
        input.closeSync();
      }
    }
    // Tags are ASCII even in the Windows-1251 files Foliate can open.
    final text = utf8.decode(bytes, allowMalformed: true);
    var depth = 0;
    var found = false;
    for (final event in parseEvents(text,
        validateDocument: !partial, validateNesting: !partial)) {
      if (event is XmlStartElementEvent) {
        if (depth == 0) {
          if (event.localName != 'FictionBook') throw const FormatException();
          // Long metadata or an image can cross the end of the probe.
          if (partial) return;
        }
        if (depth == 1 && event.localName == 'body') found = true;
        if (!event.isSelfClosing) depth++;
      } else if (event is XmlEndElementEvent) {
        depth--;
      }
    }
    if (!found) throw const FormatException();
  }

  // Only an explicit import with the original can bring an expired edition
  // back. A duplicate upload inside the 30 days must not undo a deletion.
  bool _keep(CloudBookRow? old) =>
      old != null &&
      (old.record.isDeleted
          ? !old.record.trashExpired(DateTime.now().millisecondsSinceEpoch)
          : old.fileSha256 != null);

  // The key is derived from the parent and name, so it can be reused after
  // a rename or deletion. Empty string denotes a legacy folder with no date.
  static String? folderCreatedAt(CloudDatabase db, String key) {
    final row = db.db.select(
        'SELECT create_time_iso FROM groups WHERE group_key=? AND is_deleted=0',
        [key]).firstOrNull;
    return row == null ? null : (row['create_time_iso'] as String? ?? '');
  }

  // Check before promoting the upload and again when registering it. A repair
  // must never turn a concurrent deletion into a successful duplicate result.
  void _checkTarget(CloudBookRow? old, String? repairKey, String groupKey,
      String format, String? groupCreatedAt) {
    if (repairKey != null && (old == null || old.record.isDeleted)) {
      throw const ImportTargetChanged.book();
    }
    if (groupKey != 'group:root' &&
        (old == null || old.record.isDeleted) &&
        (folderCreatedAt(db, groupKey) != groupCreatedAt ||
            !db.acceptsGroup(groupKey, format))) {
      throw const ImportTargetChanged.folder();
    }
  }

  static bool supported(String name) =>
      RegExp(r'\.(?:epub|pdf|cbz|mobi|azw3|fb2(?:\.zip)?|txt|md|markdown)$',
              caseSensitive: false)
          .hasMatch(name);

  Future<({CloudBookRow book, bool added, bool repaired})> add({
    required String fileName,
    required String device,
    Uint8List? bytes,
    File? source,
    Stream<List<int>>? upload,
    String? repairKey,
    bool hardlink = false,
    String groupKey = 'group:root',
    String? groupCreatedAt,
    void Function(CloudBookRow? previous, CloudBookRow saved, bool repaired)?
        onCommitted,
  }) async {
    if (groupKey != 'group:root') {
      groupCreatedAt ??= folderCreatedAt(db, groupKey);
      if (groupCreatedAt == null) throw const ImportTargetChanged.folder();
    }
    final name = p.posix.basename(fileName.replaceAll('\\', '/'));
    if (!supported(name)) {
      throw const FormatException('Unsupported book format');
    }
    if (upload == null && (bytes?.isEmpty ?? (await source!.length() == 0)))
      throw const FormatException('Empty book');
    final repair = repairKey == null ? null : db.getBook(repairKey);
    // New TXT imports still convert to EPUB. An explicitly requested repair
    // of a raw TXT edition must keep its original bytes and positions.
    final plain =
        name.toLowerCase().endsWith('.txt') && repair?.format != 'txt';
    final format = plain ? 'epub' : CloudDatabase.inferFormat(name);
    if (repair?.record.isDeleted == true) {
      throw const ImportTargetChanged.book();
    }
    if (repairKey != null &&
        (repair == null ||
            repairKey != 'md5:${repair.record.fileMd5}' ||
            repair.format != format)) {
      throw const FormatException('Different edition');
    }
    if (plain) {
      final text = bytes ??
          (upload == null
              ? await source!.readAsBytes()
              : await upload
                  .fold(BytesBuilder(copy: false), (b, chunk) => b..add(chunk))
                  .then<Uint8List>((b) => b.takeBytes()));
      final identity = md5.convert(text).toString();
      if (repair != null && repair.record.fileMd5 != identity) {
        throw const FormatException('Different edition');
      }
      final earlier = _converting;
      final done = Completer<void>();
      _converting = done.future;
      try {
        await earlier;
        final previous = db.getBook(SyncKeyBuilder.bookKey(
            fileMd5: identity, filePath: name, title: name));
        _checkTarget(previous, repairKey, groupKey, format, groupCreatedAt);
        if (_keep(previous))
          return (book: previous!, added: false, repaired: false);
        final epub = await _convert(text, name, store.tmpRoot);
        try {
          final originalText = await store.putBytes(text,
              kind: 'source', originalFileName: name);
          final blob = await store.ingestLocalFile(epub, kind: 'book');
          return await _register(blob, name, format, device, repairKey,
              groupKey, groupCreatedAt, originalText, onCommitted);
        } finally {
          if (await epub.exists()) await epub.delete();
        }
      } finally {
        done.complete();
      }
    }
    final ext = name.toLowerCase().endsWith('.fb2.zip')
        ? '.fb2.zip'
        : p.extension(name).toLowerCase();
    Future<void> validate(File file, String digest) async {
      // Already registered originals may predate these probes. A matching
      // repair is governed by its existing edition and the MD5 check above.
      final previous = db.getBook('md5:$digest');
      _checkTarget(previous, repairKey, groupKey, format, groupCreatedAt);
      if (repair != null || previous?.format == format) return;
      await validateDocument(file, ext);
    }

    if (source != null) await validateDocument(source, ext);
    final blob = upload != null
        ? await store.putStream(upload,
            kind: 'book',
            originalFileName: name,
            expectedMd5: repair?.record.fileMd5,
            beforePromote: validate)
        : source == null
            ? await store.putBytes(bytes!,
                kind: 'book', originalFileName: name, beforePromote: validate)
            : await store.ingestLocalFile(source,
                kind: 'book', hardlink: hardlink);
    return _register(blob, name, format, device, repairKey, groupKey,
        groupCreatedAt, null, onCommitted);
  }

  Future<({CloudBookRow book, bool added, bool repaired})> _register(
      StoredBlob blob,
      String name,
      String format,
      String device,
      String? repairKey,
      String groupKey,
      String? groupCreatedAt,
      StoredBlob? originalText,
      void Function(CloudBookRow? previous, CloudBookRow saved, bool repaired)?
          onCommitted) async {
    final fileMd5 = originalText?.md5 ?? blob.md5;
    final path = 'file/${blob.sha256}${blob.ext}';
    final key = SyncKeyBuilder.bookKey(fileMd5: fileMd5, filePath: path);
    if (repairKey != null && key != repairKey)
      throw const FormatException('Different edition');
    final previous = db.getBook(key);
    _checkTarget(previous, repairKey, groupKey, format, groupCreatedAt);
    if (_keep(previous))
      return (book: previous!, added: false, repaired: false);
    var title = name.toLowerCase().endsWith('.fb2.zip')
        ? name.substring(0, name.length - '.fb2.zip'.length)
        : p.posix.basenameWithoutExtension(name);
    var author = '';
    String? description;
    StoredBlob? cover;
    if (previous?.coverSha256 != null) {
      // A replacement upload must keep the reader's chosen cover.
    } else if (format == 'epub') {
      final meta = EpubMetadataExtractor.fromFile(
          store.absolutePath(blob.relPath), name);
      title = meta.title;
      author = meta.author;
      description = meta.description;
      if (meta.coverBytes?.isNotEmpty == true) {
        cover = await store.putBytes(meta.coverBytes!,
            kind: 'cover', originalFileName: 'cover${meta.coverExt ?? '.png'}');
      }
    } else if (format == 'pdf') {
      // A damaged or password-protected first page must not lose the original.
      try {
        final jpeg =
            await PdfTools.thumbnail(store.absolutePath(blob.relPath), 1);
        if (jpeg.isNotEmpty) {
          cover = await store.putBytes(jpeg,
              kind: 'cover', originalFileName: 'cover.jpg');
        }
      } on Exception {
        // Keep the title cover when no preview can be rendered.
      }
    } else if (format == 'cbz') {
      final page = await comics.extractCover(
          filePath: store.absolutePath(blob.relPath), cacheKey: blob.sha256);
      if (page != null && page.bytes.isNotEmpty) {
        cover = await store.putBytes(page.bytes,
            kind: 'cover', originalFileName: 'cover${page.ext}');
      }
    }
    return db.writeTxn(() {
      // Recheck after the file I/O. A retry must not reset newer metadata,
      // move progress, or silently restore a book left in Recently Deleted.
      final old = db.getBook(key);
      _checkTarget(old, repairKey, groupKey, format, groupCreatedAt);
      if (_keep(old)) {
        return (book: old!, added: false, repaired: false);
      }
      db.registerBlob(blob);
      if (originalText != null) {
        db.registerBlob(originalText);
        db.db.execute(
            'INSERT OR REPLACE INTO book_sources(book_key,sha256,filename) VALUES(?,?,?)',
            [key, originalText.sha256, name]);
      }
      final newCover = old?.coverSha256 == null ? cover : null;
      if (newCover != null) db.registerBlob(newCover);
      final stamp =
          db.nextServerHlc(nodeId: device, observe: old?.record.maxHlc);
      final now = DateTime.now().toUtc().toIso8601String();
      final record = old?.record.copyWith(
              filePath: path,
              // Only an expired reimport should use the newly chosen folder.
              groupKey: old.record.isDeleted ? groupKey : old.record.groupKey,
              coverPath: newCover == null
                  ? null
                  : 'cover/${newCover.sha256}${newCover.ext}',
              metaHlc: stamp,
              isDeleted: false,
              explicitDelete: false,
              deleteHlc: old.record.isDeleted ? stamp : old.record.deleteHlc) ??
          SyncBookRecord(
              bookKey: key,
              fileMd5: fileMd5,
              title: title,
              author: author,
              description: description,
              coverPath:
                  cover == null ? '' : 'cover/${cover.sha256}${cover.ext}',
              filePath: path,
              rating: 0,
              groupKey: groupKey,
              createTimeIso: now,
              metaHlc: stamp,
              lastReadPosition: '',
              readingPercentage: 0,
              progressUpdateTimeIso: now,
              progressHlc: HlcTimestamp.zero,
              isDeleted: false,
              deleteHlc: stamp);
      db.upsertMergedBookInTxn(record,
          sourceDevice: device,
          fileSha256: blob.sha256,
          coverSha256: newCover?.sha256,
          formatOverride: format);
      final saved = db.getBook(key)!;
      final repaired =
          old != null && !old.record.isDeleted && old.fileSha256 == null;
      // The upload receipt and the library change must survive a crash together.
      onCommitted?.call(old, saved, repaired);
      return (book: saved, added: true, repaired: repaired);
    });
  }
}
