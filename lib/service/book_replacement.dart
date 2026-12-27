import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_original.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/pdf/pdf_import_service.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

class DuplicateReplacement implements Exception {
  const DuplicateReplacement(this.title);
  final String title;
}

class ReplacementChanged extends StateError {
  ReplacementChanged() : super('Book or sync state changed');
}

/// A TXT import stores the digest of the *source*, not the generated EPUB.
/// Compare the selected bytes with the actual local file when sizes match.
Future<bool?> sameReplacementFile(File original, File source) async {
  if (!await original.exists()) return null;
  if (await original.length() != await source.length()) return false;
  final oldDigest = await MD5Service.calculateFileMd5(original.path);
  final newDigest = await MD5Service.calculateFileMd5(source.path);
  return oldDigest == null || newDigest == null ? null : oldDigest == newDigest;
}

bool resetsReadingPosition(Book book, String extension) =>
    // A selected TXT is split into new chapters. Its generated EPUB must
    // not inherit a CFI from an unrelated EPUB layout.
    p.extension(book.filePath).toLowerCase() != '.$extension';

Future<bool> keepBookOnReplacement(Book book, {SyncMetaStore? metaStore}) =>
    _wasShared(book, metaStore, discardUnpublished: false);

Future<bool> _wasShared(Book book, SyncMetaStore? metaStore,
    {required bool discardUnpublished}) async {
  final store = metaStore ?? SyncMetaStore();
  try {
    return await store.wasBookShared(book.md5, book.filePath,
        discardUnpublished: discardUnpublished);
  } finally {
    if (metaStore == null) await store.close();
  }
}

Map<String, dynamic>? _translationModes(Object? raw) {
  if (raw is String) {
    try {
      final modes = jsonDecode(raw);
      if (modes is Map<String, dynamic>) return modes;
    } on FormatException {
      // An unreadable map cannot start translation. Keep it intact.
    }
  }
  return null;
}

/// The library row is the commit point. Never write into the original path,
/// and never report a failed replacement just because cleanup was blocked.
Future<int> replaceBookFile(Book book, File source, String extension,
    {bool? keepOriginal,
    String? missingSourceMd5,
    String Function(String)? editionTitle,
    bool Function()? syncBusy,
    SyncMetaStore? metaStore}) async {
  if (book.isComic ||
      extension == 'cbz' ||
      !allowBookExtensions.contains(extension)) {
    throw UnsupportedError('Book format');
  }
  if (await source.length() == 0) throw const FormatException('Empty file');

  final original = File(getBasePath(syncFilePath(book.filePath, 'file')));
  if (missingSourceMd5 != null && await original.exists()) {
    throw ReplacementChanged();
  }
  if (needsBookOriginal(book, extension)) {
    final selected =
        missingSourceMd5 ?? await MD5Service.calculateFileMd5(source.path);
    if (selected == book.md5?.toLowerCase()) {
      // The confirmed copy must still match. Never fall through to replacing
      // the book or creating a new edition if it changed after the preview.
      await restoreBookOriginal(book, source, extension, syncBusy: syncBusy);
      return book.id;
    }
  }
  final format = extension == 'txt' ? 'epub' : extension;
  final title = String.fromCharCodes(book.title.runes.take(20))
      .replaceAll(RegExp(r'[<>:"/\\|?*#%&@$^+=\[\]{}`~;!\x00-\x1f\x7f]'), '_')
      .trim();
  final path = 'file/$title-${const Uuid().v4()}.$format';
  final candidate = File(getBasePath(path));
  File? converted;
  bool committed = false;
  Future<void> Function()? undoTranslation;
  try {
    if (extension == 'txt') converted = await convertFromTxt(source);
    await candidate.parent.create(recursive: true);
    await (converted ?? source).copy(candidate.path);
    switch (format) {
      case 'epub':
        await validateEpub(candidate.path);
      case 'pdf':
        await PdfImportService.extractImportData(candidate);
      default:
        await getBookMetadata(candidate, validateOnly: true);
    }
    final digest = await MD5Service.calculateFileMd5(candidate.path);
    if (digest == null) throw const FileSystemException('Unreadable file');
    if (missingSourceMd5 != null &&
        extension != 'txt' &&
        digest != missingSourceMd5) {
      throw ReplacementChanged();
    }
    // A legacy path-only row may acquire its digest during the next sync.
    // Do not create two editions which would then become the same book.
    var originalDigest = book.md5?.trim().toLowerCase();
    if ((originalDigest == null || originalDigest.isEmpty) &&
        await original.exists() &&
        await original.length() == await candidate.length()) {
      originalDigest = await MD5Service.calculateFileMd5(original.path);
    }

    if (book.isPdf) {
      final queue = PdfPersistenceCoordinator.instance;
      if (queue.pendingProgressForBook(book.id) != null &&
          !(await queue.flushAll()).allSucceeded) {
        throw StateError('Cannot save PDF progress');
      }
    }

    final (savedId, removeOriginal) =
        await bookDao.writeTransaction((txn) async {
      // Read the latest progress and notes, but never replace a different
      // edition that arrived while the picker or confirmation was open.
      final current = await txn.query(BookDao.table,
          where:
              "id = ? AND is_deleted = 0 AND file_path = ? AND COALESCE(file_md5, '') = ?",
          whereArgs: [book.id, book.filePath, book.md5 ?? '']);
      if (current.isEmpty ||
          syncBusy?.call() == true ||
          (missingSourceMd5 != null && original.existsSync())) {
        throw ReplacementChanged();
      }
      // Sync identifies editions by digest. A second active row with this
      // digest would merge unrelated progress and notes on the next sync.
      final duplicates = await txn.query(BookDao.table,
          columns: ['title'],
          where: 'id <> ? AND is_deleted = 0 AND file_md5 = ? COLLATE NOCASE',
          whereArgs: [book.id, digest],
          limit: 1);
      if (duplicates.isNotEmpty) {
        throw DuplicateReplacement(duplicates.first['title'] as String? ?? '');
      }
      final shared = await _wasShared(book, metaStore,
          discardUnpublished: keepOriginal != true);
      if (keepOriginal != null && keepOriginal != shared) {
        throw ReplacementChanged();
      }
      final now = DateTime.now().toIso8601String();
      final changes = {
        'file_path': path,
        'file_md5': digest,
        if (resetsReadingPosition(book, extension)) ...{
          'last_read_position': '',
          'reading_percentage': 0.0,
        },
      };
      if (shared) {
        final title = current.single['title'] as String? ?? '';
        if (originalDigest == digest) {
          throw DuplicateReplacement(title);
        }
        final savedId = await txn.insert(BookDao.table, {
          ...current.single,
          'id': null,
          'title': editionTitle?.call(title) ??
              p.basenameWithoutExtension(source.path),
          'create_time': now,
          ...changes,
        });
        // Keep large notes inside SQLite. References still identify the
        // quoted edition. Reading time belongs to the original book only.
        const fields = 'content, cfi, chapter, type, color, create_time, '
            'update_time, reader_note, reference_json, excerpt_sources_json';
        await txn.rawInsert(
            'INSERT INTO tb_notes (book_id, $fields) '
            'SELECT ?, $fields FROM tb_notes WHERE book_id = ?',
            [savedId, book.id]);
        return (savedId, false);
      }
      if (originalDigest != digest) {
        // Non-AI translation resumes by row ID. Detach this one permission
        // before the new bytes become visible, and reverse it on rollback.
        const key = 'bookTranslationModes';
        final prefs = Prefs().prefs;
        final modes = _translationModes(prefs.get(key));
        final id = book.id.toString();
        if (modes != null && modes[id] is String) {
          final mode = modes.remove(id);
          undoTranslation = () async {
            final latest = _translationModes(prefs.get(key));
            if (latest == null || latest.containsKey(id)) return;
            latest[id] = mode;
            if (!await prefs.setString(key, jsonEncode(latest))) {
              throw StateError('Cannot restore translation mode');
            }
          };
          if (!await prefs.setString(key, jsonEncode(modes))) {
            throw StateError('Cannot detach translation mode');
          }
        }
      }
      await txn.update(BookDao.table, changes,
          where: 'id = ?', whereArgs: [book.id]);
      final remaining = await txn.query(BookDao.table,
          columns: ['id'],
          where: "replace(file_path, char(92), '/') = ?",
          whereArgs: [book.filePath.replaceAll('\\', '/')],
          limit: 1);
      return (book.id, remaining.isEmpty);
    }, changedBookFromResult: (value) => value.$1);
    committed = true;
    if (savedId == book.id) {
      // This override is keyed by the reused row ID. Clear it only after
      // commit, before any async cleanup or sync can observe the new edition.
      if (originalDigest != digest) Prefs().resetPdfConfigForBook(savedId);
      await BookIndex.instance.remove(book.id, replacedPath: book.fileFullPath);
      if (removeOriginal) await _discard(original);
    }
    return savedId;
  } finally {
    try {
      if (!committed) await undoTranslation?.call();
    } finally {
      if (!committed) await _discard(candidate);
      if (converted != null) await _discard(converted);
    }
  }
}

Future<void> _discard(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException catch (error) {
    AnxLog.warning('Book replacement cleanup failed (${error.runtimeType})');
  }
}
