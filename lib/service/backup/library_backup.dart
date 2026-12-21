import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/local_translations.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart' as p;

const libraryPreferencesFile = 'anx_shared_prefs.json';

/// Restores the live library inside Sync.restoreLibrary's exclusive section.
/// A missing preferences file is valid for old archives. A null result means
/// that the file could not be read, otherwise the result counts bad entries.
Future<int?> restoreLibraryBackup(Directory extractedDir) async {
  final translations =
      await LocalTranslations.capture(await DBHelper().database);
  int? skipped;
  await BackupRestoreService.restoreFromExtractedDir(
    extractedDir: extractedDir,
    documentsDir: await getAnxDocumentDir(),
    databasesDir: await getAnxDataBasesDir(),
    closeDatabase: DBHelper.close,
    beforeSwap: translations.detach,
    openAndVerifyDatabase: () async {
      final db = await DBHelper().initDB();
      await db.rawQuery('SELECT COUNT(*) FROM tb_books');
    },
    afterRollback: translations.undo,
    restorePrefs: (dir) async {
      skipped = await _restorePreferences(dir, translations);
    },
  );
  return skipped;
}

Future<int?> _restorePreferences(
    String dir, LocalTranslations translations) async {
  try {
    await translations.remap(await DBHelper().database);
    final file = File(p.join(dir, libraryPreferencesFile));
    if (!await file.exists()) return 0;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is Map<String, dynamic>) {
      return await Prefs().applyLibraryBackupPrefsMap(decoded);
    }
    AnxLog.warning('Library preferences have an unexpected format');
  } catch (e) {
    // FormatException may quote raw JSON from an old, unredacted backup.
    AnxLog.warning(
        'Library preferences could not be restored (${e.runtimeType})');
  }
  return null;
}
