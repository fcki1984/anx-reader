import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import 'api_helpers.dart';

/// Only completed server decisions survive backup. Never retain a client path,
/// an inbox selection token, a session, a transfer manifest or a notification.
class ImportResults {
  static const _pageSize = 100;

  static void save(CloudDatabase db, String name, Map<String, dynamic> result,
      {String source = 'shelf', bool edition = false, int? finishedAt}) {
    final outcome = result['error'] != null
        ? 'failed'
        : result['isDeleted'] == true
            ? 'deleted'
            : result['alreadyExists'] == true
                ? 'duplicate'
                : result['repaired'] == true
                    ? 'repaired'
                    : edition
                        ? 'edition'
                        : 'imported';
    final file = p.posix.basename(name.replaceAll('\\', '/'));
    db.db.execute('''
      INSERT INTO web_import_results(source,file_name,book_key,outcome,error_code,finished_at_ms)
      VALUES (?,?,?,?,?,?)
    ''', [
      source,
      file,
      result['bookKey'],
      outcome,
      result['error'],
      finishedAt ?? DateTime.now().millisecondsSinceEpoch,
    ]);
  }

  static Future<Response> list(
      CloudDatabase db, BlobStore store, Request request) async {
    if (!requirePrincipal(request).viaCookie) {
      return jsonError(403, 'web_only', 'Web session required.');
    }
    final source = request.url.queryParameters['source'];
    if (source != 'scan' && source != 'shelf') {
      return jsonError(400, 'invalid_source', 'Unknown import source.');
    }
    // Newer imports cannot shift or duplicate the older pages being viewed.
    final cursor = request.url.queryParameters['before'];
    final parts = cursor?.split('.');
    final time = parts?.length == 2 ? int.tryParse(parts!.first) : null;
    final id = parts?.length == 2 ? int.tryParse(parts!.last) : null;
    if (cursor != null && (time == null || id == null || id < 1)) {
      return jsonError(400, 'invalid_cursor', 'Invalid import result cursor.');
    }
    final rows = db.db.select('''
      SELECT r.*, b.title, b.is_deleted, f.rel_path, f.size_bytes,
             s.sha256 AS text_sha, t.rel_path AS text_path, t.size_bytes AS text_size
      FROM web_import_results r LEFT JOIN books b ON b.book_key=r.book_key
        LEFT JOIN blobs f ON f.sha256=b.file_sha256
        LEFT JOIN book_sources s ON s.book_key=b.book_key
        LEFT JOIN blobs t ON t.sha256=s.sha256
      WHERE r.source=? ${cursor == null ? '' : 'AND (r.finished_at_ms,r.id) < (?,?)'}
      ORDER BY r.finished_at_ms DESC,r.id DESC LIMIT ?
    ''', [
      source,
      if (cursor != null) ...[time, id],
      _pageSize + 1
    ]);
    final files = <String, bool>{};
    Future<bool> present(String? path, int? size) async {
      if (path == null) return false;
      if (!files.containsKey(path)) {
        final stat = await File(store.absolutePath(path)).stat();
        files[path] =
            stat.type == FileSystemEntityType.file && stat.size == size;
      }
      return files[path]!;
    }

    final results = <Map<String, dynamic>>[];
    for (final row in rows.take(_pageSize)) {
      results.add({
        'fileName': row['file_name'],
        'outcome': row['outcome'],
        'finishedAtMs': row['finished_at_ms'],
        if (row['error_code'] != null) 'errorCode': row['error_code'],
        if (row['book_key'] != null) 'bookKey': row['book_key'],
        if (row['title'] != null) ...{
          'title': row['title'],
          'isDeleted': row['is_deleted'] == 1,
          'hasFile': await present(row['rel_path'], row['size_bytes']),
          if (row['text_sha'] != null)
            'hasTextSource': await present(row['text_path'], row['text_size']),
        },
      });
    }
    final last = rows.take(_pageSize).lastOrNull;
    return jsonOk({
      'limit': _pageSize,
      if (rows.length > _pageSize)
        'nextCursor': '${last!['finished_at_ms']}.${last['id']}',
      'results': results,
    });
  }
}
