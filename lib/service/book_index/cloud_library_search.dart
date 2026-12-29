import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:crypto/crypto.dart';

import 'book_index.dart';

class CloudPassage {
  CloudPassage._(this.bookKey, this.sha, this.title, this.chapter, this.text,
      this.locator, this.format, this._excerpt, this._focus);

  final String bookKey, sha, title, chapter, text, locator, format;
  final String _excerpt;
  final String? _focus;
  static String _compact(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  static CloudPassage? parse(Map row, {String? literal}) {
    if (row['entityType'] != 'passage') return null;
    final value = row['preview'];
    if (value is! String || value.trim().isEmpty) return null;
    // Older servers can ignore the exact flag. Never label a bag-of-words
    // result as a literal match when talking to such an installation.
    if (literal != null &&
        !_compact(value)
            .toLowerCase()
            .contains(_compact(literal).toLowerCase())) {
      return null;
    }
    final snippet = row['snippet'];
    final context = snippet is Map &&
            snippet['match'] is String &&
            (snippet['match'] as String).isNotEmpty
        ? "${snippet['pre'] ?? ''}${snippet['match']}${snippet['post'] ?? ''}"
        : value;
    return CloudPassage._(
      row['bookKey'] as String,
      row['fileSha256'] as String? ?? '',
      row['title'] as String,
      row['chapter'] as String,
      value,
      row['locator'] as String,
      (row['format'] as String? ?? '').toLowerCase(),
      context,
      literal,
    );
  }

  /// A title alone cannot identify an edition. A cloud-only format can
  /// always be previewed, without downloading or converting an original.
  Future<Book?> localBook() async {
    if (!const {'epub', 'pdf'}.contains(format) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) {
      return null;
    }
    bool compatible(Book book) =>
        BookIndex.supports(book) && book.isPdf == (format == 'pdf');
    if (bookKey.startsWith('md5:')) {
      final match = await bookDao.uniqueActiveBookByMd5(bookKey.substring(4));
      return match != null && compatible(match) ? match : null;
    }
    // Older entries may have a path key until the file digest is backfilled.
    final candidates = (await bookDao.selectNotDeleteBooks()).where((book) =>
        compatible(book) &&
        SyncKeyBuilder.bookKey(
                fileMd5: book.md5,
                filePath: book.filePath,
                title: book.title) ==
            bookKey);
    return candidates.length == 1 ? candidates.single : null;
  }

  /// Cloud FTS offsets are not PDFium offsets. Verify the actual local bytes
  /// and recover a native anchor from a unique excerpt in that same edition.
  Future<BookPassage?> resolve(Book book) async {
    final file = File(book.fileFullPath);
    if (!await file.exists()) return null;
    final index = BookIndex.instance;
    final key = await index.fileKey(book);
    if ((await sha256.bind(file.openRead()).first).toString() != sha) {
      return null;
    }
    final page = book.isPdf ? PdfLocator.extractPageNumber(locator) : null;
    if (book.isPdf && page == null) return null;
    return index.resolveExcerpt(book, key.split(':').last, _excerpt,
        pdfPage: page, focus: _focus);
  }
}

/// One explicit request, pinned to the current signed-in library. The local
/// search engine never constructs this job or contacts a server.
class CloudLibrarySearch {
  CloudLibrarySearch(this.query, {required this.semantic})
      : _client = SyncClientFactory.currentClient;
  final CloudSyncClient? _client;
  final String query;
  final bool semantic;
  final direct = <CloudPassage>[];
  final related = <CloudPassage>[];
  bool loading = false;
  bool failed = false;
  bool semanticFailed = false;
  bool partial = false;
  bool hasMore = false;
  bool _stopped = false;
  int indexed = 0, total = 0, _offset = 0;
  int? semanticBooks, semanticTotal;
  bool get current =>
      !_stopped &&
      _client != null &&
      identical(_client, SyncClientFactory.currentClient);
  void stop() => _stopped = true;

  Future<void> run(void Function() changed) async {
    if (_stopped || loading || query.isEmpty) return;
    loading = true;
    failed = false;
    changed();
    try {
      if (!current) throw StateError('Library disconnected');
      final first = _offset == 0;
      final reply = await _client!.searchPassages(query, offset: _offset);
      if (!current) throw StateError('Library disconnected');
      final status = reply['status'] as Map;
      indexed = status['indexedBooks'] as int;
      total = status['totalBooks'] as int;
      partial = indexed < total ||
          status['indexing'] == true ||
          status['indexError'] == true ||
          (status['limitedBooks'] ?? 0) > 0 ||
          (status['pdfGapBooks'] ?? 0) > 0;
      final rows = reply['hits'] as List;
      direct.addAll(rows
          .whereType<Map>()
          .map((row) => CloudPassage.parse(row, literal: query))
          .whereType<CloudPassage>());
      hasMore = reply['hasMore'] == true && rows.isNotEmpty;
      _offset += rows.length;
      changed();
      if (first && semantic && current) {
        try {
          final model = await _client.passageModelStatus();
          if (!current) return;
          final selected = model['selected'];
          if (selected is! String || selected.isEmpty || selected == 'off') {
            throw StateError('No model selected');
          }
          final selectedModel = (model['models'] as List?)
              ?.whereType<Map>()
              .where((m) => m['key'] == selected)
              .firstOrNull;
          semanticBooks = selectedModel?['readyBooks'] as int?;
          semanticTotal = model['books'] as int?;
          if (semanticBooks == 0 || selectedModel?['available'] == false) {
            throw StateError('Cloud model unavailable');
          }
          final ranked =
              await _client.searchPassages(query, semanticModel: selected);
          if (!current) return;
          related.addAll((ranked['hits'] as List)
              .whereType<Map>()
              .map(CloudPassage.parse)
              .whereType<CloudPassage>());
        } catch (_) {
          semanticFailed = true;
        }
      }
      related.removeWhere((hit) => direct.any((word) =>
          hit.bookKey == word.bookKey &&
          hit.sha == word.sha &&
          word.text.contains(hit.text)));
    } catch (_) {
      failed = true;
    } finally {
      loading = false;
      if (!current) {
        direct.clear();
        related.clear();
        failed = true;
      }
      if (!_stopped) changed();
    }
  }
}
