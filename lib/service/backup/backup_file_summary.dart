import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Count active catalogue rows, including books that only exist in the cloud.
/// Only inspect the supplied file folder. A ZIP must never borrow a matching
/// file from the device that is about to import it.
class BackupFileSummary {
  const BackupFileSummary(this.books, this.missing);

  final int books;
  final List<String> missing;
  int get available => books - missing.length;

  static Future<BackupFileSummary> read(Database db, Directory root) async {
    final rows = await db.query('tb_books',
        columns: ['title', 'file_path'],
        where: 'coalesce(is_deleted, 0) = 0',
        orderBy: 'id');
    final files = <String>{};
    final folder = Directory(p.join(root.path, 'file'));
    if (await folder.exists()) {
      await for (final entry
          in folder.list(recursive: true, followLinks: false)) {
        if (entry is File &&
            !entry.path.endsWith('.part') &&
            (await entry.stat()).size > 0) {
          files.add(
              p.relative(entry.path, from: root.path).replaceAll('\\', '/'));
        }
      }
    }
    final missing = <String>[];
    for (final row in rows) {
      final path = (row['file_path'] as String? ?? '').replaceAll('\\', '/');
      if (files.contains(path)) continue;
      final title = (row['title'] as String? ?? '').trim();
      missing.add(title.isEmpty ? p.posix.basename(path) : title);
    }
    return BackupFileSummary(rows.length, missing);
  }

  String describe(L10n t) => [
        t.backupFileSummary(books, available),
        if (missing.isNotEmpty) t.backupMissingFiles,
        if (missing.isNotEmpty) missing.join(' · '),
      ].join('\n');
}
