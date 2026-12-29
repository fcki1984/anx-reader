import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import 'api_helpers.dart';

/// Only completed server decisions survive backup. Never retain a client path,
/// an inbox selection token, a session, a transfer manifest or a notification.
class ImportResults {
  static const _limit = 100;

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
      INSERT INTO web_import_results(source,file_name,book_key,outcome,finished_at_ms)
      VALUES (?,?,?,?,?)
    ''', [
      source,
      file,
      result['bookKey'],
      outcome,
      finishedAt ?? DateTime.now().millisecondsSinceEpoch,
    ]);
    db.db.execute('''
      DELETE FROM web_import_results WHERE source=? AND id NOT IN (
        SELECT id FROM web_import_results WHERE source=?
        ORDER BY finished_at_ms DESC, id DESC LIMIT ?
      )
    ''', [source, source, _limit]);
  }

  static Response list(CloudDatabase db, Request request) {
    if (!requirePrincipal(request).viaCookie) {
      return jsonError(403, 'web_only', 'Web session required.');
    }
    final source = request.url.queryParameters['source'];
    if (source != 'scan' && source != 'shelf') {
      return jsonError(400, 'invalid_source', 'Unknown import source.');
    }
    final rows = db.db.select('''
      SELECT r.*, b.title, b.is_deleted, b.file_sha256
      FROM web_import_results r LEFT JOIN books b ON b.book_key=r.book_key
      WHERE r.source=? ORDER BY r.finished_at_ms DESC,r.id DESC LIMIT ?
    ''', [source, _limit]);
    return jsonOk({
      'limit': _limit,
      'results': [
        for (final row in rows)
          {
            'fileName': row['file_name'],
            'outcome': row['outcome'],
            'finishedAtMs': row['finished_at_ms'],
            if (row['book_key'] != null) 'bookKey': row['book_key'],
            if (row['title'] != null) ...{
              'title': row['title'],
              'isDeleted': row['is_deleted'] == 1,
              'hasFile': (row['file_sha256'] as String?)?.isNotEmpty == true,
            },
          }
      ],
    });
  }
}
