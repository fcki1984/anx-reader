import 'dart:async';
import 'dart:io';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

// Current app database version
const int currentDbVersion = 7;

const createBookSQL = '''
CREATE TABLE tb_books (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT,
  cover_path TEXT,
  file_path TEXT,
  last_read_position TEXT,
  reading_percentage REAL,
  author TEXT,
  is_deleted INTEGER,
  description TEXT,
  create_time TEXT,
  update_time TEXT
)
''';

const createThemeSQL = '''
CREATE TABLE tb_themes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  background_color TEXT,
  text_color TEXT,
  background_image_path TEXT
)
''';

const createStyleSQL = '''
CREATE TABLE tb_styles (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  font_size REAL,
  font_family TEXT,
  line_height REAL,
  letter_spacing REAL,
  word_spacing REAL,
  paragraph_spacing REAL,
  side_margin REAL,
  top_margin REAL,
  bottom_margin REAL
)
''';

const primaryTheme1 = '''
INSERT INTO tb_themes (background_color, text_color, background_image_path) VALUES ('fffbfbf3', 'ff343434', '')
''';
const primaryTheme2 = '''
INSERT INTO tb_themes (background_color, text_color, background_image_path) VALUES ('ff040404', 'fffeffeb', '')
''';

const createNoteSQL = '''
CREATE TABLE tb_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  book_id INTEGER,
  content TEXT,
  cfi TEXT,
  chapter TEXT,
  type TEXT,
  color TEXT,
  create_time TEXT,
  update_time TEXT
)
''';

const createReadingTimeSQL = '''
CREATE TABLE tb_reading_time (
  id INTEGER PRIMARY KEY,
  book_id INTEGER,
  date TEXT,
  reading_time INTEGER
)
''';

const createGroupSQL = '''
CREATE TABLE tb_groups (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT,
  parent_id INTEGER,
  is_deleted INTEGER DEFAULT 0,
  create_time TEXT,
  update_time TEXT,
  FOREIGN KEY (parent_id) REFERENCES tb_groups(id)
)
''';

class DBHelper {
  static bool needsCoverRepair = false;
  static final DBHelper _instance = DBHelper._internal();
  static Database? _database;
  static int? upgradedFrom;

  factory DBHelper() {
    return _instance;
  }

  DBHelper._internal();

  Future<Database> get database async {
    if (LibraryWorkspace.onlineLibrary) {
      throw StateError('Cloud libraries do not use the local database');
    }
    if (_database != null) return _database!;
    _database = await initDB();
    return _database!;
  }

  // Preserve v7 backup compatibility. Extend existing local libraries
  // in place, keeping old snapshots and the external reader compatible.
  static Future<void> ensureFolderOrderColumn(DatabaseExecutor db) async {
    final columns = await db.rawQuery('PRAGMA table_info(tb_groups)');
    if (columns.isEmpty) return;
    for (final name in ['manual_order', 'shelf', 'shelf_orders']) {
      if (!columns.any((c) => c['name'] == name)) {
        await db.execute('ALTER TABLE tb_groups ADD COLUMN $name TEXT');
      }
    }
    final bookColumns = await db.rawQuery('PRAGMA table_info(tb_books)');
    if (!bookColumns.any((c) => c['name'] == 'group_id')) return;
    await db.execute('''UPDATE tb_groups SET shelf = (
      SELECT CASE WHEN MIN(lower(file_path) LIKE '%.cbz')=1 THEN 'comic'
                  WHEN MAX(lower(file_path) LIKE '%.cbz')=0 THEN 'book'
                  WHEN COUNT(*)>0 THEN 'mixed' END
      FROM tb_books WHERE group_id=tb_groups.id AND is_deleted=0
    ) WHERE shelf IS NULL AND id!=0 AND is_deleted=0''');
  }

  static Future<void> ensureBookDeletionColumn(DatabaseExecutor db) async {
    final columns = await db.rawQuery('PRAGMA table_info(tb_books)');
    if (columns.isNotEmpty &&
        !columns.any((c) => c['name'] == 'deleted_at_ms')) {
      await db.execute('ALTER TABLE tb_books ADD COLUMN deleted_at_ms INTEGER');
    }
    if (columns.isNotEmpty &&
        !columns.any((c) => c['name'] == 'last_read_at')) {
      await db.execute('ALTER TABLE tb_books ADD COLUMN last_read_at TEXT');
    }
  }

  static Future<void> _ensureReaderColumns(Database db) async {
    await ensureNoteReferenceColumn(db);
    await ensureFolderOrderColumn(db);
    await ensureBookDeletionColumn(db);
  }

  static Future<void> ensureNoteReferenceColumn(DatabaseExecutor db) async {
    final columns = await db.rawQuery('PRAGMA table_info(tb_notes)');
    if (columns.isNotEmpty &&
        !columns.any((c) => c['name'] == 'reference_json')) {
      await db.execute('ALTER TABLE tb_notes ADD COLUMN reference_json TEXT');
    }
    if (columns.isNotEmpty &&
        !columns.any((c) => c['name'] == 'excerpt_sources_json')) {
      await db
          .execute('ALTER TABLE tb_notes ADD COLUMN excerpt_sources_json TEXT');
    }
  }

  Future<Database> initDB() async {
    if (LibraryWorkspace.onlineLibrary) {
      throw StateError('Cloud libraries do not use the local database');
    }
    int dbVersion = currentDbVersion;
    switch (AnxPlatform.type) {
      case AnxPlatformEnum.macos:
      case AnxPlatformEnum.android:
      case AnxPlatformEnum.ohos:
        final databasePath = await getAnxDataBasesPath();
        final path = join(databasePath, 'app_database.db');
        final db = await openDatabase(
          path,
          version: dbVersion,
          onCreate: (db, version) async {
            await onUpgradeDatabase(db, 0, version);
          },
          onUpgrade: onUpgradeDatabase,
          onOpen: _ensureReaderColumns,
        );
        _database = db;
        return db;
      case AnxPlatformEnum.ios:
      case AnxPlatformEnum.windows:
      case AnxPlatformEnum.linux:
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;

        final databasePath = await getAnxDataBasesPath();
        AnxLog.info('Database: database path: $databasePath');
        final path = join(databasePath, 'app_database.db');

        final db = await databaseFactory.openDatabase(
          path,
          options: OpenDatabaseOptions(
            version: dbVersion,
            onCreate: (db, version) async {
              await onUpgradeDatabase(db, 0, version);
            },
            onUpgrade: onUpgradeDatabase,
            onOpen: _ensureReaderColumns,
          ),
        );
        _database = db;
        return db;
    }
  }

  static Future<void> close() async {
    await _database?.close();
    _database = null;
  }

  /// Checkpoint WAL to merge data into main database file
  /// Returns true if checkpoint was successful or not needed
  static Future<bool> checkpointWal() async {
    try {
      final db = await DBHelper().database;
      // Use rawQuery instead of execute for PRAGMA wal_checkpoint
      // because it returns a result row which can cause issues with execute()
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      AnxLog.info('Database: WAL checkpoint completed');
      return true;
    } catch (e) {
      AnxLog.warning('Database: WAL checkpoint failed: $e');
      return false;
    }
  }

  /// Get the path to the WAL file for a database
  static String getWalPath(String dbPath) => '$dbPath-wal';

  /// Get the path to the SHM file for a database
  static String getShmPath(String dbPath) => '$dbPath-shm';

  /// Check if WAL files exist for a database and have content
  static bool hasWalFiles(String dbPath) {
    final walFile = File(getWalPath(dbPath));
    return walFile.existsSync() && walFile.lengthSync() > 0;
  }

  /// Delete WAL auxiliary files
  static Future<void> cleanupWalFiles(String dbPath) async {
    try {
      final walFile = File(getWalPath(dbPath));
      final shmFile = File(getShmPath(dbPath));
      if (walFile.existsSync()) await walFile.delete();
      if (shmFile.existsSync()) await shmFile.delete();
      AnxLog.info('Database: WAL files cleaned up');
    } catch (e) {
      AnxLog.warning('Database: Failed to cleanup WAL files: $e');
    }
  }

  /// Create a snapshot of the database for upload using VACUUM INTO
  /// This avoids closing the database or locking it for long periods
  static Future<String> prepareUploadSnapshot() async {
    try {
      final db = await DBHelper().database;
      final cacheDir = await getAnxCacheDir();
      final timestamp = DateTime.now().microsecondsSinceEpoch;
      final snapshotPath = join(cacheDir.path, 'snapshot_aaaa_$timestamp.db');

      // Ensure any existing file is removed
      final snapshotFile = File(snapshotPath);
      if (snapshotFile.existsSync()) {
        await snapshotFile.delete();
      }

      // VACUUM INTO creates a transactionally consistent copy
      // It works even if the DB is in WAL mode and open
      try {
        // Use string interpolation instead of binding for VACUUM INTO
        // as some SQLite wrappers/versions don't support bindings in VACUUM statements
        final escapedPath = snapshotPath.replaceAll("'", "''");
        await db.execute("VACUUM INTO '$escapedPath'");
      } catch (e) {
        AnxLog.warning('Database: VACUUM INTO failed ($e)');

        // Fallback strategy for platforms with older SQLite versions
        // (SQLite 3.27.0+ required for VACUUM INTO support)
        AnxLog.info('Database: Using fallback strategy (Checkpoint+Copy)');

        // 1. Force Checkpoint to ensure all WAL data is written to main DB file
        final checkpoint = await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        if (checkpoint.isEmpty || checkpoint.first.values.first != 0) {
          throw StateError('Cannot create a consistent database snapshot');
        }

        // 2. Copy file manually
        final databasePath = await getAnxDataBasesPath();
        final dbPath = join(databasePath, 'app_database.db');
        await File(dbPath).copy(snapshotPath);
      }

      AnxLog.info('Database: Created snapshot at $snapshotPath');

      // Ensure the snapshot has a clean header (Legacy mode)
      // This guarantees the uploaded file is compatible with all platforms
      await fixDatabaseHeader(snapshotPath);
      // A local delete intent belongs to this device's last Sync v2 baseline.
      // Backups must carry only the resulting visible rows.
      final copy = await openDatabase(snapshotPath, singleInstance: false);
      try {
        await copy.execute('DROP TABLE IF EXISTS anx_cloud_binding');
        await copy.execute('DROP TABLE IF EXISTS anx_pending_time_delete');
        await copy.execute('DROP TABLE IF EXISTS anx_pending_time_apply');
      } finally {
        await copy.close();
      }

      return snapshotPath;
    } catch (e) {
      AnxLog.severe('Database: Failed to create snapshot: $e');
      rethrow;
    }
  }

  /// Directly patch the database file header to switch from WAL mode to Legacy mode
  /// WAL mode sets the file format byte (offset 18) and version byte (offset 19) to 2
  /// We need to reset them to 1 (Legacy) to allow opening without -wal file
  static Future<void> fixDatabaseHeader(String dbPath) async {
    try {
      final file = File(dbPath);
      if (!file.existsSync()) return;

      // 1. Check header first to avoid expensive read/write if not needed
      bool needsPatch = false;
      final raf = await file.open(mode: FileMode.read);
      try {
        if (await raf.length() > 20) {
          await raf.setPosition(18);
          final writeVersion = await raf.readByte();
          final readVersion = await raf.readByte();

          if (writeVersion == 2 || readVersion == 2) {
            needsPatch = true;
            AnxLog.info(
                'Database: Detected WAL mode in header (v$writeVersion/v$readVersion), patching to Legacy mode');
          }
        }
      } finally {
        await raf.close();
      }

      // 2. Patch if needed logic (Read-Modify-Write)
      if (needsPatch) {
        final bytes = await file.readAsBytes();
        if (bytes.length > 20) {
          bytes[18] = 1; // Write version: 1 (Legacy)
          bytes[19] = 1; // Read version: 1 (Legacy)

          await file.writeAsBytes(bytes, flush: true);
          AnxLog.info('Database: patched header 18, 19 to 1 successfully');
        }
      }
    } catch (e) {
      AnxLog.warning('Database: Failed to patch database header: $e');
    }
  }

  /// Get the latest modification time including WAL file
  /// This ensures we detect changes even if they're only in the WAL
  static DateTime getLatestModTime(String dbPath) {
    final dbFile = File(dbPath);
    final walFile = File(getWalPath(dbPath));

    DateTime dbTime = dbFile.existsSync()
        ? dbFile.lastModifiedSync()
        : DateTime.fromMillisecondsSinceEpoch(0);

    if (walFile.existsSync()) {
      DateTime walTime = walFile.lastModifiedSync();
      if (walTime.isAfter(dbTime)) {
        return walTime;
      }
    }

    return dbTime;
  }

  // v1/v2 already stored the extension. Keep usable paths intact. Timestamp
  // names with colons are invalid on Windows and cannot be synced. Copy only
  // referenced files, leaving originals usable if the upgrade rolls back.
  static Future<void> _migrateLegacyPaths(Database db) async {
    final rows =
        await db.query('tb_books', columns: ['id', 'file_path', 'cover_path']);
    for (final row in rows) {
      for (final folder in ['file', 'cover']) {
        final key = '${folder}_path';
        final old = (row[key] as String?)?.replaceAll('\\', '/');
        if (old == null ||
            !old.contains(':') ||
            old != '$folder/${posix.basename(old)}') {
          continue;
        }
        final source = File(getBasePath(old));
        if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final suffix = folder == 'file' ? 'epub' : 'png';
        final path = '$folder/${const Uuid().v4()}.$suffix';
        final copy = File(getBasePath(path));
        await copy.create(exclusive: true);
        try {
          await source.copy(copy.path);
          await db.update('tb_books', {key: path},
              where: 'id = ?', whereArgs: [row['id']]);
        } catch (_) {
          await copy.delete();
          rethrow;
        }
      }
    }
  }

  Future<void> onUpgradeDatabase(
      Database db, int oldVersion, int newVersion) async {
    AnxLog.info('Database: upgrade database from $oldVersion to $newVersion');
    switch (oldVersion) {
      case 0:
        AnxLog.info('Database: create database version $newVersion');
        await db.execute(createBookSQL);
        await db.execute(createNoteSQL);
        await db.execute(createThemeSQL);
        await db.execute(createStyleSQL);
        await db.execute(createReadingTimeSQL);
        await db.execute(primaryTheme1);
        await db.execute(primaryTheme2);
        continue case1;
      case1:
      case 1:
        // add a column (rating) to tb_books
        await db.execute('ALTER TABLE tb_books ADD COLUMN rating REAL');
        // remove '/data/user/0/com.anxcye.anx_reader/app_flutter/' from file_path & cover_path
        await db.execute(
            "UPDATE tb_books SET file_path = REPLACE(file_path, '/data/user/0/com.anxcye.anx_reader/app_flutter/', '')");
        await db.execute(
            "UPDATE tb_books SET cover_path = REPLACE(cover_path, '/data/user/0/com.anxcye.anx_reader/app_flutter/', '')");
        continue case2;
      case2:
      case 2:
        if (oldVersion != 0) await _migrateLegacyPaths(db);
        continue case3;
      case3:
      case 3:
        if (oldVersion != 0) {
          // remove former book style
          Prefs().removeBookStyle();
          needsCoverRepair = true;
        }
        continue case4;
      case4:
      case 4:
        // add a column (group_id) to tb_books, and set all group_id to 0 default
        await db.execute("ALTER TABLE tb_books ADD COLUMN group_id INTEGER");
        await db.execute("UPDATE tb_books SET group_id = 0");
        continue case5;
      case5:
      case 5:
        // add a column (reader_note) to tb_notes, null default
        await db.execute("ALTER TABLE tb_notes ADD COLUMN reader_note TEXT");
        continue case6;
      case6:
      case 6:
        // create groups table and migrate existing data
        await db.execute(createGroupSQL);
        // add a column (file_md5) to tb_books
        await db.execute("ALTER TABLE tb_books ADD COLUMN file_md5 TEXT");

        // Insert root group
        await db.execute(
            "INSERT INTO tb_groups (id, name, parent_id, create_time, update_time) VALUES (0, 'Root', NULL, datetime('now'), datetime('now'))");

        // Get all unique group_ids from books
        final List<Map<String, dynamic>> uniqueGroups = await db.rawQuery('''
          SELECT DISTINCT group_id
          FROM tb_books
          WHERE group_id IS NOT NULL AND group_id != 0
        ''');

        // Create groups for existing group_ids
        for (var i = 0; i < uniqueGroups.length; i++) {
          final groupId = uniqueGroups[i]['group_id'];
          await db.execute('''
            INSERT INTO tb_groups (id, name, parent_id, create_time, update_time)
            VALUES (?, '...', 0, datetime('now'), datetime('now'))
          ''', [groupId]);
        }
    }

    if (oldVersion != 0 && Prefs().cloudSyncEnabled) {
      upgradedFrom = oldVersion;
    }
  }
}
