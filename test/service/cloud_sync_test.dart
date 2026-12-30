import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/utils/epub_js.dart';
import 'package:anx_reader/providers/bookmark.dart' show bookmarksFromRows;
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_sync_core/anx_sync_core.dart'
    show NoteTypeCodec, HlcTimestamp;
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/sync/cloud/reading_assets.dart';
import 'package:anx_reader/service/sync/cloud/cloud_book_files.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart'
    show CatalogItem, CompanionCatalog, SessionRole;
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/library_copy.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/load_default_font.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/v2/reading_time_checkpoint.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fixtures/embedding_bench/sample_book.dart' show writeEpub;
import '../support/cloud_test_server.dart';

class _TestDevice {
  _TestDevice({
    required this.name,
    required this.rootDir,
    required this.db,
    required this.metaStore,
    required this.client,
  });

  final String name;
  final Directory rootDir;
  final Database db;
  final SyncMetaStore metaStore;
  final CloudSyncClient client;

  Future<CloudSyncResult> sync({
    bool syncBookBlobs = true,
    bool syncCovers = true,
    bool allowComicFiles = false,
  }) {
    final engine = CloudSyncEngine(
      metaStore: metaStore,
      resolveBasePath: (rel) async => p.join(rootDir.path, rel),
    );
    return engine.runSync(
      client: client,
      localDb: db,
      options: CloudSyncOptions(
        syncBookBlobs: syncBookBlobs,
        syncCovers: syncCovers,
        allowComicFiles: allowComicFiles,
        baseDirPath: rootDir.path,
      ),
    );
  }

  Future<void> dispose() async {
    client.close();
    await metaStore.close();
    await db.close();
  }
}

Future<Database> _openLocalLibraryDb(String dbPath) async {
  sqfliteFfiInit();
  return databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      version: currentDbVersion,
      singleInstance: false,
      onCreate: (db, version) async {
        await DBHelper().onUpgradeDatabase(db, 0, version);
        await DBHelper.ensureNoteReferenceColumn(db);
        await DBHelper.ensureFolderOrderColumn(db);
        await DBHelper.ensureBookDeletionColumn(db);
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory serverTempDir;
  late Process serverProcess;
  late String serverUrl;
  const masterPassword = cloudTestPassword;

  Future<(Process, String)> startServer(String directory) =>
      startCloudTestServer(serverTempDir, directory);

  setUpAll(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    serverTempDir = await Directory.systemTemp.createTemp('anx_cloud_m2_srv_');
    (serverProcess, serverUrl) = await startServer('data');
  });

  tearDownAll(() async {
    await stopCloudTestServer(serverProcess);
    if (serverTempDir.existsSync()) {
      await serverTempDir.delete(recursive: true);
    }
  });

  Future<_TestDevice> createDevice(String name, String platform,
      {String? baseUrl}) async {
    final root = await Directory.systemTemp.createTemp('anx_cloud_dev_$name');
    await Directory(p.join(root.path, 'file')).create(recursive: true);
    await Directory(p.join(root.path, 'cover')).create(recursive: true);
    final db = await _openLocalLibraryDb(p.join(root.path, 'app_database.db'));
    final meta =
        SyncMetaStore(dbPathOverride: p.join(root.path, 'sync_meta.db'));
    await meta.setDeviceName(name);
    final devId = await meta.getOrCreateDeviceId();

    final login = await CloudSyncClient.loginDevice(
      url: baseUrl ?? serverUrl,
      password: masterPassword,
      deviceId: devId,
      deviceName: name,
      platform: platform,
      useCertificateTrust: false,
    );
    final client = CloudSyncClient(
      baseUrl: login.baseUrl,
      token: login.token,
      deviceId: login.deviceId,
      libraryId: login.libraryId,
      generation: login.generation,
      useCertificateTrust: false,
    );
    return _TestDevice(
      name: name,
      rootDir: root,
      db: db,
      metaStore: meta,
      client: client,
    );
  }

  Future<void> destroyDevice(_TestDevice dev) async {
    await dev.dispose();
    if (dev.rootDir.existsSync()) {
      await dev.rootDir.delete(recursive: true);
    }
  }

  group('shelf synchronization', () {
    late Process shelfProcess;
    late String shelfUrl;
    setUpAll(() async {
      (shelfProcess, shelfUrl) = await startServer('shelf-conflicts');
    });
    tearDownAll(() => stopCloudTestServer(shelfProcess));
    Future<(_TestDevice, _TestDevice)> pair(String scenario) async {
      final a =
          await createDevice('Phone-$scenario', 'android', baseUrl: shelfUrl);
      addTearDown(() => destroyDevice(a));
      final b =
          await createDevice('PC-$scenario', 'windows', baseUrl: shelfUrl);
      addTearDown(() => destroyDevice(b));
      return (a, b);
    }

    Future<CloudSyncResult> sync(_TestDevice dev) async {
      final result = await dev.sync(syncBookBlobs: false, syncCovers: false);
      expect(result.success, isTrue,
          reason: '${dev.name} · ${result.errorMessage}');
      return result;
    }

    // Each pair starts from the same directory snapshot. All edits below are
    // offline SQLite writes, then use the real cloud engine and HTTP service.
    for (final legacy in [true, false]) {
      for (final rename in [true, false]) {
        final scenario =
            '${legacy ? "claim" : "create"}-${rename ? "rename" : "dissolve"}';
        test(
            'shelf conflict recovers after $scenario without deleting the winning folder',
            () async {
          final (a, b) = await pair(scenario);
          final name = 'Shared $scenario';
          final alternative = 'Alternative $scenario';
          final headers = {
            'Authorization': 'Bearer ${a.client.token}',
            'X-Anx-Library': a.client.libraryId,
            'X-Anx-Generation': a.client.generation,
            'Content-Type': 'application/json',
          };
          final url = Uri.parse('$shelfUrl/api/groups');
          Future<Map?> remoteFolder(String label) async {
            final result = await http.get(url, headers: headers);
            final rows =
                jsonDecode(utf8.decode(result.bodyBytes))['groups'] as List;
            return rows.where((g) => g['name'] == label).firstOrNull as Map?;
          }

          Future<int> assign(_TestDevice dev, String shelf) async {
            final stamp = DateTime.now().toUtc().toIso8601String();
            if (!legacy) {
              return dev.db.insert('tb_groups', {
                'name': name,
                'parent_id': 0,
                'is_deleted': 0,
                'shelf': shelf,
                'create_time': stamp,
                'update_time': stamp,
              });
            }
            final row = (await dev.db.query('tb_groups',
                    where: 'name=? AND is_deleted=0', whereArgs: [name]))
                .single;
            expect(row['shelf'], isNull);
            await dev.db.update(
                'tb_groups', {'shelf': shelf, 'update_time': stamp},
                where: 'id=?', whereArgs: [row['id']]);
            return row['id'] as int;
          }

          Future<int> put(_TestDevice dev, int group, String file) {
            final hash = md5.convert(utf8.encode('$scenario-$file')).toString();
            return dev.db.insert(
                'tb_books',
                Book.mock()
                    .copyWith(
                      id: -1,
                      title: '$scenario-$file',
                      md5: hash,
                      filePath: 'file/$scenario-$file',
                      groupId: group,
                      lastReadPosition: 'anchor',
                      readingPercentage: .2,
                    )
                    .toMap());
          }

          if (legacy) {
            final response = await http.post(url,
                headers: headers, body: jsonEncode({'name': name}));
            expect(response.statusCode, 201);
          }
          await put(a, 0, 'other.epub');
          await sync(a);
          await sync(b);
          final idA = await assign(a, 'book');
          final bShelf = !legacy && !rename ? 'book' : 'comic';
          final bFile = bShelf == 'comic' ? 'b.cbz' : 'b.epub';
          final idB = await assign(b, bShelf);
          final hasMember = legacy != rename;
          if (hasMember) await put(a, idA, 'a.epub');
          await put(b, idB, bFile);
          await sync(a);
          final winner = (await remoteFolder(name))!;
          expect(winner['shelf'], 'book');
          final conflict =
              await b.sync(syncBookBlobs: false, syncCovers: false);
          expect(conflict.success, isFalse);
          expect(conflict.failure, SyncFailure.conflict);
          expect(conflict.folderConflict?.shelf, 'book');
          expect(conflict.folderConflict?.name, name);
          expect(await remoteFolder(name), winner);

          final now = DateTime.now().toUtc().toIso8601String();
          await b.db.transaction((txn) async {
            await txn.update(
                'tb_groups',
                {
                  if (rename) 'name': alternative else 'is_deleted': 1,
                  'update_time': now,
                },
                where: 'id=?',
                whereArgs: [idB]);
            if (!rename) {
              await txn.update('tb_books', {'group_id': 0},
                  where: 'group_id=?', whereArgs: [idB]);
            }
            final other = (await txn.query('tb_books',
                    where: 'title=?', whereArgs: ['$scenario-other.epub']))
                .single;
            await txn.update(
                'tb_books',
                {
                  'last_read_position': 'after-$scenario',
                  'reading_percentage': .54,
                  'update_time': now,
                },
                where: 'id=?',
                whereArgs: [other['id']]);
            await txn.insert('tb_notes', {
              'book_id': other['id'],
              'content': 'note-$scenario',
              'type': 'highlight',
              'color': '66CCFF',
              'chapter': 'Chapter',
              'cfi': 'epubcfi(/6/2!/4/2/1:0)',
              'create_time': now,
              'update_time': now,
            });
          });
          await sync(b);
          await sync(a);
          expect(await remoteFolder(name), winner);
          expect((await remoteFolder(alternative))?['shelf'],
              rename ? 'comic' : null);
          for (final dev in [a, b]) {
            final groups =
                await dev.db.query('tb_groups', where: 'is_deleted=0');
            final books = await dev.db.query('tb_books');
            final active = groups.singleWhere((g) => g['name'] == name);
            expect(active['shelf'], 'book');
            expect(active['create_time'], winner['createTimeIso']);
            Map<String, Object?> book(String file) =>
                books.singleWhere((b) => b['title'] == '$scenario-$file');
            if (hasMember) expect(book('a.epub')['group_id'], active['id']);
            expect(
                book(bFile)['group_id'],
                rename
                    ? groups.singleWhere((g) => g['name'] == alternative)['id']
                    : 0);
            expect(book('other.epub')['last_read_position'], 'after-$scenario');
            final notes = await dev.db.query('tb_notes',
                where: 'book_id=?', whereArgs: [book('other.epub')['id']]);
            expect(notes.single['content'], 'note-$scenario');
          }
          expect((await sync(b)).remotePushed, isFalse);
          expect(await remoteFolder(name), winner);
        });
      }
    }

    test(
        'shelf folders survive offline edits, independent resets and a Web rename',
        () async {
      final (a, b) = await pair('mixed');

      final now = DateTime.now().toUtc().toIso8601String();
      const name = 'Shared book and comic folder';
      final id = await a.db.insert('tb_groups', {
        'name': name,
        'parent_id': 0,
        'is_deleted': 0,
        'shelf': 'mixed',
        'create_time': now,
        'update_time': now,
      });
      final keys = <String>[];
      for (final file in ['a.epub', 'b.epub', 'c.cbz', 'd.cbz']) {
        final hash = md5.convert(utf8.encode('shelf-213-$file')).toString();
        keys.add('md5:$hash');
        await a.db.insert(
            'tb_books',
            Book.mock()
                .copyWith(
                    id: -1,
                    title: 'Folder $file',
                    md5: hash,
                    filePath: 'file/$file',
                    groupId: id,
                    readingPercentage: .2,
                    lastReadPosition: 'anchor')
                .toMap());
      }
      await a.db.update('tb_groups', {'manual_order': jsonEncode(keys)},
          where: 'id=?', whereArgs: [id]);
      await sync(a);
      await sync(b);
      Future<Map<String, Object?>> row(_TestDevice dev,
              [String label = name]) async =>
          (await dev.db.query('tb_groups',
                  where: 'name=? AND is_deleted=0', whereArgs: [label]))
              .single;

      Future<void> order(
          _TestDevice dev, String shelf, List<String> values) async {
        final old = await row(dev);
        final active = (shelf == 'book' ? keys.take(2) : keys.skip(2)).toSet();
        await dev.db.update(
            'tb_groups',
            {
              'shelf_orders': FolderOrder.edit(
                  old['shelf_orders'] as String?, shelf, values),
              'manual_order': FolderOrder.project(
                  old['manual_order'] as String?, active, values),
              'update_time': DateTime.now().toIso8601String(),
            },
            where: 'id=?',
            whereArgs: [old['id']]);
      }

      expect((await row(b))['shelf'], 'mixed');
      final comics = [keys[3], keys[2]];
      // Both clients start at the same old order and make offline changes.
      await order(a, 'book', []);
      await order(b, 'comic', comics);
      await sync(a);
      await sync(b);
      await sync(a);
      for (final dev in [a, b]) {
        final after = await row(dev);
        final orders = FolderOrder.decode(after['shelf_orders'] as String?);
        expect(orders['book']['keys'], isEmpty);
        expect(orders['comic']['keys'], comics);
      }
      final headers = {
        'Authorization': 'Bearer ${a.client.token}',
        'X-Anx-Library': a.client.libraryId,
        'X-Anx-Generation': a.client.generation,
        'Content-Type': 'application/json',
      };
      final list =
          await http.get(Uri.parse('$shelfUrl/api/groups'), headers: headers);
      final folder = (jsonDecode(utf8.decode(list.bodyBytes))['groups'] as List)
          .singleWhere((g) => g['name'] == name);
      final web = await http.patch(
          Uri.parse('$shelfUrl/api/groups/${folder['groupKey']}'),
          headers: headers,
          body: jsonEncode(
              {'name': 'Renamed shared folder', 'hlc': folder['hlc']}));
      expect(web.statusCode, 200, reason: web.body);
      await sync(a);
      await sync(b);
      for (final dev in [a, b]) {
        final after = await row(dev, 'Renamed shared folder');
        final orders = FolderOrder.decode(after['shelf_orders'] as String?);
        expect(orders['book']['keys'], isEmpty);
        expect(orders['comic']['keys'], comics);
        final members = await dev.db
            .query('tb_books', where: 'group_id=?', whereArgs: [after['id']]);
        expect(members, hasLength(4));
        expect(
            members.every((b) => b['last_read_position'] == 'anchor'), isTrue);
      }
      await sync(a);
      expect(
          (await a.sync(syncBookBlobs: false, syncCovers: false)).remotePushed,
          isFalse);
    });

    for (final staleOrder in [true, false]) {
      test(
          'shelf conflict protects a reused name from an older move and order $staleOrder',
          () async {
        final (a, b) = await pair('reuse-$staleOrder');
        final name = 'Reused name $staleOrder';
        Future<Map<String, Object?>> active(_TestDevice dev) async =>
            (await dev.db.query('tb_groups',
                    where: 'name=? AND is_deleted=0', whereArgs: [name]))
                .single;
        Future<int> create(String stamp) => a.db.insert('tb_groups', {
              'name': name,
              'parent_id': 0,
              'is_deleted': 0,
              'shelf': 'book',
              'create_time': stamp,
              'update_time': stamp,
            });
        Future<String> add(_TestDevice dev, int id, String label) async {
          final title = '$name-$label';
          final hash = md5.convert(utf8.encode(title)).toString();
          await dev.db.insert(
              'tb_books',
              Book.mock()
                  .copyWith(
                    id: -1,
                    title: title,
                    md5: hash,
                    filePath: 'file/$hash.epub',
                    groupId: id,
                  )
                  .toMap());
          return 'md5:$hash';
        }

        final first = await create(DateTime.now().toUtc().toIso8601String());
        final x = await add(a, first, 'one'), y = await add(a, first, 'two');
        await a.db.update(
            'tb_groups',
            {
              'manual_order': jsonEncode([x, y]),
              'shelf_orders': FolderOrder.edit(null, 'book', [x, y]),
            },
            where: 'id=?',
            whereArgs: [first]);
        await sync(a);
        await sync(b);
        final old = (await active(b))['id'] as int;
        if (staleOrder) {
          await b.db.update(
              'tb_groups',
              {
                'manual_order': jsonEncode([y, x]),
                'shelf_orders': FolderOrder.edit(null, 'book', [y, x]),
                'update_time': DateTime.now().toUtc().toIso8601String(),
              },
              where: 'id=?',
              whereArgs: [old]);
        }
        await add(b, old, 'offline');
        // A dissolves and recreates the same name before its next sync.
        final created = DateTime.now().toUtc().toIso8601String();
        await a.db.update(
            'tb_groups', {'is_deleted': 1, 'update_time': created},
            where: 'id=?', whereArgs: [first]);
        await a.db.update('tb_books', {'group_id': 0},
            where: 'group_id=?', whereArgs: [first]);
        final second = await create(created);
        await add(a, second, 'new');
        await sync(a);
        await sync(b);
        await sync(a);
        for (final dev in [a, b]) {
          final group = await active(dev);
          expect(group['create_time'], created);
          expect(group['shelf_orders'], isNull);
          expect(group['manual_order'], isNull);
          final rows = await dev.db
              .query('tb_books', where: 'title LIKE ?', whereArgs: ['$name-%']);
          expect(rows, hasLength(4));
          for (final row in rows) {
            expect(
                row['group_id'], row['title'] == '$name-new' ? group['id'] : 0);
          }
          expect((await sync(dev)).remotePushed, isFalse);
        }
      });
    }

    for (final recreate in [false, true]) {
      test(
          'shelf conflict keeps a newly arrived member on replacement $recreate',
          () async {
        final (a, b) = await pair('member-$recreate');
        final name = 'Peer added a member $recreate';
        final stamp = DateTime.now().toUtc().toIso8601String();
        final id = await a.db.insert('tb_groups', {
          'name': name,
          'parent_id': 0,
          'is_deleted': 0,
          'shelf': 'book',
          'create_time': stamp,
          'update_time': stamp,
        });
        Future<List<Map<String, Object?>>> folders(_TestDevice dev) =>
            dev.db.query('tb_groups',
                where: 'name=? AND is_deleted=0', whereArgs: [name]);
        Future<void> dissolve() async {
          final group = (await folders(b)).single;
          await b.db.update(
              'tb_groups',
              {
                'is_deleted': 1,
                'update_time': DateTime.now().toUtc().toIso8601String(),
              },
              where: 'id=?',
              whereArgs: [group['id']]);
          await b.db.update('tb_books', {'group_id': 0},
              where: 'group_id=?', whereArgs: [group['id']]);
        }

        await sync(a);
        await sync(b);
        await dissolve();
        if (recreate) {
          final created = DateTime.now().toUtc().toIso8601String();
          await b.db.insert('tb_groups', {
            'name': name,
            'parent_id': 0,
            'is_deleted': 0,
            'shelf': 'book',
            'create_time': created,
            'update_time': created,
          });
        }
        final title = 'Arrived after review $recreate';
        final hash = md5.convert(utf8.encode(title)).toString();
        await a.db.insert(
            'tb_books',
            Book.mock()
                .copyWith(
                  id: -1,
                  title: title,
                  md5: hash,
                  filePath: 'file/newcomer-$recreate.epub',
                  groupId: id,
                )
                .toMap());
        await sync(a);
        if (recreate) {
          final rejected =
              await b.sync(syncBookBlobs: false, syncCovers: false);
          expect(rejected.folderConflict?.name, name);
          await b.db.update(
              'tb_groups',
              {
                'name': 'My replacement',
                'update_time': DateTime.now().toUtc().toIso8601String()
              },
              where: 'name=? AND is_deleted=0',
              whereArgs: [name]);
        }
        await sync(b);
        final active = (await folders(b)).single;
        final book =
            (await b.db.query('tb_books', where: 'title=?', whereArgs: [title]))
                .single;
        expect(book['group_id'], active['id']);
        expect((await sync(b)).remotePushed, isFalse);
        // A new explicit dissolution, now including the unseen member, succeeds.
        await dissolve();
        await sync(b);
        await sync(a);
        expect(await folders(a), isEmpty);
        expect(
            (await a.db.query('tb_books', where: 'title=?', whereArgs: [title]))
                .single['group_id'],
            0);
      });
    }

    // Solve the same name against the version both devices actually saw.
    for (final action in ['empty', 'evacuate', 'dissolve', 'rename']) {
      test('shelf source generation $action preserves unrelated changes',
          () async {
        final (a, b) = await pair('source-$action');
        final name = 'Source $action';
        final across = action == 'empty' || action == 'evacuate';
        final first = DateTime.now().toUtc().toIso8601String();
        Future<int> create(String owner, String created) =>
            a.db.insert('tb_groups', {
              'name': name,
              'parent_id': 0,
              'is_deleted': 0,
              'shelf': owner,
              'create_time': created,
              'update_time': created,
            });
        Future<Map<String, Object?>> active(_TestDevice dev) async =>
            (await dev.db.query('tb_groups',
                    where: 'name=? AND is_deleted=0', whereArgs: [name]))
                .single;
        Future<int> add(String file, int id) async {
          final title = '$name-$file';
          final hash = md5.convert(utf8.encode(title)).toString();
          return a.db.insert(
              'tb_books',
              Book.mock()
                  .copyWith(
                    id: -1,
                    title: title,
                    md5: hash,
                    filePath: 'file/source-$action-$file',
                    groupId: id,
                    lastReadPosition: 'before',
                    readingPercentage: .2,
                  )
                  .toMap());
        }

        Future<Map<String, Object?>> book(_TestDevice dev, String file) async =>
            (await dev.db.query('tb_books',
                    where: 'title=?', whereArgs: ['$name-$file']))
                .single;
        Future<void> dissolve(_TestDevice dev, int id, String when) async {
          await dev.db.update(
              'tb_groups', {'is_deleted': 1, 'update_time': when},
              where: 'id=?', whereArgs: [id]);
          await dev.db.update('tb_books', {'group_id': 0},
              where: 'group_id=?', whereArgs: [id]);
        }

        final old = await create('book', first);
        final x = await add('x.epub', action == 'empty' ? 0 : old);
        final y = await add('y.cbz', 0);
        await add('other.epub', 0);
        await sync(a);
        await sync(b);
        final created = DateTime.now().toUtc().toIso8601String();
        if (!across) {
          final id = (await active(b))['id'] as int;
          if (action == 'rename') {
            await b.db.update(
                'tb_groups', {'name': '$name offline', 'update_time': created},
                where: 'id=?', whereArgs: [id]);
          } else {
            await dissolve(b, id, created);
          }
        }
        await dissolve(a, old, created);
        final next = await create(across ? 'comic' : 'book', created);
        await a.db.update('tb_books', {'group_id': next},
            where: 'id=?', whereArgs: [across ? y : x]);
        final writer = across ? a : b;
        final other = await book(writer, 'other.epub');
        await writer.db.update(
            'tb_books',
            {
              'last_read_position': 'after-$action',
              'reading_percentage': .54,
              'update_time': created,
            },
            where: 'id=?',
            whereArgs: [other['id']]);
        await writer.db.insert('tb_notes', {
          'book_id': other['id'],
          'content': 'note-$action',
          'type': 'highlight',
          'color': '66CCFF',
          'chapter': 'Chapter',
          'cfi': 'epubcfi(/6/2!/4/2/1:0)',
          'create_time': created,
          'update_time': created,
        });
        await sync(a);
        await sync(b);
        await sync(a);
        for (final dev in [a, b]) {
          final folder = await active(dev);
          expect(folder['shelf'], across ? 'comic' : 'book');
          expect(folder['create_time'], created);
          expect((await book(dev, 'x.epub'))['group_id'],
              across ? 0 : folder['id']);
          expect((await book(dev, 'y.cbz'))['group_id'],
              across ? folder['id'] : 0);
          final outside = await book(dev, 'other.epub');
          expect(outside['last_read_position'], 'after-$action');
          final notes = await dev.db.query('tb_notes',
              where: 'book_id=?', whereArgs: [outside['id']]);
          expect(notes.single['content'], 'note-$action');
          expect((await sync(dev)).remotePushed, isFalse);
        }
      });
    }

    test(
        'an unpublished deletion cannot eclipse a later folder on a slower clock',
        () async {
      final (a, b) = await pair('abandoned');
      const name = 'Abandoned offline';
      final future = DateTime.utc(2099).toIso8601String();
      await b.db.insert('tb_groups', {
        'name': name,
        'parent_id': 0,
        'shelf': 'comic',
        'is_deleted': 1,
        'create_time': future,
        'update_time': future,
      });
      await sync(b);
      final created = DateTime.now().toUtc().toIso8601String();
      await a.db.insert('tb_groups', {
        'name': name,
        'parent_id': 0,
        'shelf': 'book',
        'is_deleted': 0,
        'create_time': created,
        'update_time': created,
      });
      await sync(a);
      await sync(b);
      final current = (await b.db.query('tb_groups',
              where: 'name=? AND is_deleted=0', whereArgs: [name]))
          .single;
      expect(current['shelf'], 'book');
      expect(current['create_time'], created);
      expect((await sync(b)).remotePushed, isFalse);
    });
  });

  test(
      'local, cloud A and B have separate books, prefs, drafts, queue and files',
      () async {
    final root = await Directory.systemTemp.createTemp('library_switch_');
    testDocumentsPathOverride = root.path;
    testTempDirOverride = Directory(p.join(root.path, 'temp'))..createSync();
    testCacheDirOverride = Directory(p.join(root.path, 'cache'))..createSync();
    Future<void> start() async {
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    }

    addTearDown(() async {
      testDocumentsPathOverride = null;
      testTempDirOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      await start();
      await root.delete(recursive: true);
    });
    final local = Prefs();
    SharedPreferences.setMockInitialValues({'cloudSyncEnabled': true});
    await start();
    expect(local.cloudSyncEnabled, isFalse);
    Future<void> verify(String tag, {bool write = false}) async {
      final path = await getAnxDocumentsPath();
      final dir = await getAnxDataBasesPath();
      final file = File(p.join(path, 'same.epub'));
      for (final storage in [await getAnxTempDir(), await getAnxCacheDir()]) {
        final marker = File(p.join(storage.path, 'same.cache'));
        if (write) {
          expect(marker.existsSync(), isFalse);
          await marker.writeAsString(tag);
        }
        expect(await marker.readAsString(), tag);
      }
      final db = await _openLocalLibraryDb(p.join(dir, 'library.db'));
      final meta = SyncMetaStore(dbPathOverride: p.join(dir, 'sync_meta.db'));
      try {
        if (write) {
          expect(await db.query('tb_books'), isEmpty);
          expect(await meta.getKv('pending'), isNull);
          expect(file.existsSync(), isFalse);
          expect(local.prefs.getString('draft'), isNull);
          expect(local.epubIsolatedExercises, isFalse);
          local.epubIsolatedExercises = tag != 'B';
          await local.prefs.setString('draft', tag);
          await file.writeAsString(tag);
          await meta.setKv('pending', tag);
          final now = DateTime.now().toIso8601String();
          await db.insert('tb_books', {
            'title': 'same',
            'description': tag,
            'author': 'Anon',
            'file_path': 'same.epub',
            'file_md5': md5.convert(utf8.encode(tag)).toString(),
            'cover_path': '',
            'last_read_position': '',
            'reading_percentage': 0.35,
            'is_deleted': 0,
            'rating': 0.0,
            'group_id': 0,
            'create_time': now,
            'update_time': now
          });
        }
        expect((await db.query('tb_books')).single['description'], tag);
        expect(await file.readAsString(), tag);
        expect(await meta.getKv('pending'), tag);
        expect(local.prefs.getString('draft'), tag);
        expect(local.epubIsolatedExercises, tag != 'B');
        expect(local.prefs.getKeys().any(LibraryWorkspace.reserved), isFalse);
        expect(jsonEncode(await local.buildLibraryBackupPrefsMap()),
            isNot(contains('test-device-token')));
      } finally {
        await db.close();
        await meta.close();
      }
    }

    await verify('local', write: true);
    final preview = await CloudSyncClient.previewLibrary(
        url: serverUrl, password: masterPassword, useCertificateTrust: false);
    expect(preview['token'], isNull);
    expect(preview['supportsBookCopy'], true);
    expect(preview['supportsOnlineVisit'], true);
    expect(preview.containsKey('copyCatalog'), false);
    expect(preview['bookCount'], 0);
    await start(); // cancellation has no effect, even on restart
    await verify('local');
    final a = <String, dynamic>{
      ...preview,
      'url': serverUrl,
      'deviceId': 'phone',
      'token': 'test-device-token'
    };
    final b = {...a, 'libraryId': 'second-library'};
    await LibraryWorkspace.scheduleCloud(a);
    await verify('local');
    await start();
    expect(local.cloudSyncEnabled, isTrue);
    await verify('A', write: true);
    await LibraryWorkspace.scheduleCloud(b);
    expect(local.cloudSyncEnabled, isFalse);
    await start();
    await verify('B', write: true);
    expect(LibraryWorkspace.owns(a), isFalse);
    await LibraryWorkspace.scheduleCloud(a);
    await start();
    await verify('A');
    await LibraryWorkspace.scheduleLocal();
    await start();
    await verify('local');
    expect(LibraryWorkspace.cloud, isFalse);
  });

  test(
      'switch guards transfers, keeps device transport and grants no memory upload',
      () async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    final raw = Prefs().prefs;
    await raw.setString('lastAppVersion', '2.1');
    await raw.setString('httpProxyHost', 'host.test');
    await raw.setInt('httpProxyPort', 8123);
    await raw.setBool('httpProxyEnabled', true);
    await raw.setString(
        CertificateTrustService.preferenceKey,
        jsonEncode({
          'anx-cloud': {'one.test:444': 'a' * 64, 'two.test:443': 'b' * 64},
          'private': {'one.test:444': 'c' * 64},
        }));
    expect(LibraryWorkspace.beginChange(busy: true), isFalse);
    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    expect(LibraryWorkspace.transferBlocked, isTrue);
    expect(LibraryWorkspace.beginChange(busy: false), isFalse);
    LibraryWorkspace.finishChange();
    expect(LibraryWorkspace.transferBlocked, isFalse);
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://one.test:444',
      'deviceId': 'phone',
      'token': 'sample',
      'libraryId': 'one',
      'generation': 'a'
    });
    expect(LibraryWorkspace.transferBlocked, isTrue);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    expect(Prefs().lastAppVersion, '2.1');
    expect(Prefs().httpProxyHost, 'host.test');
    expect(Prefs().httpProxyEnabled, isTrue);
    expect(Prefs().httpProxyPort, 8123);
    expect(
        jsonDecode(
            Prefs().prefs.getString(CertificateTrustService.preferenceKey)!),
        {
          'anx-cloud': {'one.test:444': 'a' * 64}
        });
    expect(ReadingData.enabled, isNot(contains(ReadingData.memories)));
    expect(ReadingData.enabled, contains(ReadingData.skills));
    await ReadingData.memories.enable(LibraryWorkspace.scope!, true);
    expect(ReadingData.enabled, contains(ReadingData.memories));
    expect(jsonEncode(await Prefs().buildLibraryBackupPrefsMap()),
        isNot(contains('host.test')));
  });

  test('empty cloud and second device do not push defaults or credentials',
      () async {
    final first = await createDevice('Phone-preferences', 'android');
    addTearDown(() => destroyDevice(first));
    final second = await createDevice('PC-preferences', 'windows');
    addTearDown(() => destroyDevice(second));
    Future<void> start([_TestDevice? dev]) async {
      SharedPreferences.setMockInitialValues({});
      if (dev != null) await LibraryWorkspace.scheduleCloud(dev.client.config);
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    }

    addTearDown(() => start());
    Future<int> syncPreferences(_TestDevice dev) async {
      final store = SyncMetaStore(
          dbPathOverride: p.join(dev.rootDir.path, 'prefs.db'),
          accountScope: LibraryWorkspace.scope);
      var uploaded = 0;
      try {
        await store.setKv('device_id', dev.client.deviceId);
        await PreferenceSync(store, PreferenceAccess.current()).sync(
            client: dev.client,
            clock: await store.loadClock(),
            device: dev.client.deviceId,
            database: dev.db,
            onUploaded: () => uploaded++,
            onApplied: () {},
            apply: (_, write) => write());
        return uploaded;
      } finally {
        await store.close();
      }
    }

    await start(first);
    expect(await syncPreferences(first), 0);
    var historyWrites = 0;
    await SyncOptionalModules.syncAiHistory(
        client: first.client,
        metaStore: first.metaStore,
        localDeviceId: first.client.deviceId,
        localBookIdToKey: {},
        bookKeyToLocalId: {},
        readLocalHistory: () async => [],
        replaceLocalHistory: (_) async {},
        onUploaded: () => historyWrites++);
    expect(historyWrites, 0);
    await Prefs().prefs.setBool('bookshelfListView', true);
    await Prefs().prefs.setString(
        'localTavily',
        jsonEncode({
          'url': 'https://example.test/search',
          'apiKey': 'never-transfer-this'
        }));
    expect(await syncPreferences(first), 2);
    final raw = await first.client.getPreferenceGroup('group_search');
    expect(jsonEncode(raw), contains('example.test'));
    expect(jsonEncode(raw), isNot(contains('never-transfer-this')));
    expect(await syncPreferences(first), 0);
    await start(second);
    await Prefs().prefs.setBool('bookshelfListView', false);
    expect(await syncPreferences(second), 0);
    expect(Prefs().prefs.getBool('bookshelfListView'), isTrue);
    expect(Prefs().prefs.getString('localTavily'),
        isNot(contains('never-transfer-this')));
    await Prefs().prefs.setBool('bookshelfListView', false);
    expect(await syncPreferences(second), 1);
    expect(await syncPreferences(second), 0);
  });

  test('portable preferences survive Web edits and native reconnect', () async {
    const font = '书体.otf', paper = '纸.jpg';
    final original = documentPath, originalUrl = serverUrl;
    final (server, url) = await startServer('portable-settings');
    serverUrl = url;
    final devices = <_TestDevice>[];
    addTearDown(() async {
      documentPath = original;
      serverUrl = originalUrl;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      for (final dev in devices) {
        await destroyDevice(dev);
      }
      await stopCloudTestServer(server);
    });
    final phone = await createDevice('preferences-phone', 'android');
    devices.add(phone);
    final web = await createDevice('preferences-web', 'web');
    devices.add(web);
    final pc = await createDevice('preferences-pc', 'windows');
    devices.add(pc);
    final headers = {
      'Authorization': 'Bearer ${web.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': web.client.libraryId,
      'X-Anx-Generation': web.client.generation,
    };
    final prefs = Prefs();
    Future<void> start(_TestDevice dev) async {
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud(dev.client.config);
      LibraryWorkspace.simulateRestart();
      await prefs.initPrefs();
      documentPath = (await LibraryWorkspace.directory(dev.rootDir)).path;
    }

    Future<void> pull(_TestDevice dev) async {
      final store = SyncMetaStore(
          dbPathOverride: p.join(documentPath, 'prefs.db'),
          accountScope: LibraryWorkspace.scope);
      try {
        await store.setKv('device_id', dev.client.deviceId);
        final access = PreferenceAccess.current(),
            clock = await store.loadClock();
        await SyncOptionalModules.syncSettings(
            client: dev.client,
            metaStore: store,
            clock: clock,
            localDeviceId: dev.client.deviceId,
            syncGeneral: prefs.syncGeneralSettings,
            syncApiKeys: prefs.syncAiApiKeys,
            syncAppearance: prefs.syncAppearanceSettings,
            access: access);
        await PreferenceSync(store, access).sync(
            client: dev.client,
            clock: clock,
            device: dev.client.deviceId,
            database: dev.db,
            onUploaded: () {},
            onApplied: () {},
            apply: (_, write) => write());
      } finally {
        await store.close();
      }
    }

    Future<void> patch(String group, Map<String, dynamic> fields,
        {int status = 200}) async {
      final r = await http.patch(Uri.parse('$url/api/preferences/$group'),
          headers: headers, body: jsonEncode(fields));
      expect(r.statusCode, status, reason: '$group ${r.body}');
    }

    Future<Map> read(String group) async {
      final r = await http.get(Uri.parse('$url/api/preferences/values/$group'),
          headers: headers);
      expect(r.statusCode, 200);
      final result = jsonDecode(utf8.decode(r.bodyBytes));
      expect(result['conflicts'], isEmpty);
      return result['values'];
    }

    void verify({required bool edited}) {
      expect(prefs.themeMode.name, edited ? 'light' : 'dark');
      expect(prefs.bookshelfListView, !edited);
      expect(prefs.noteLayout.name, edited ? 'compact' : 'journal');
      expect(prefs.prefs.getInt('comicDefaultWidth'), edited ? 89 : 82);
      expect(prefs.ttsRate, edited ? 1.15 : .85);
      expect(prefs.translateTo.code, edited ? 'de' : 'fr');
      expect(prefs.translationRequirements, edited ? '' : '保留专名');
      expect(prefs.bookStyle.fontSize, edited ? 1.9 : 1.65);
      expect(prefs.bookStyle.lineHeight, 1.7);
      expect(prefs.readTheme.textColor, 'FF16425A');
      expect(prefs.effectiveReadTheme(false, []).textColor, 'FF16425A');
      expect(prefs.pageTurnStyle.name, edited ? 'slide' : 'curl');
      expect(prefs.epubIsolatedExercises, !edited);
      expect(prefs.codeHighlightTheme.code, 'github');
      expect(prefs.bgimg.path, paper);
      final savedFont = FontModel.fromJson(prefs.prefs.getString('font')!);
      expect(savedFont.name, FontModel.cssFamilyForFileName(font));
      expect(savedFont.litePath, font);
      expect(prefs.customCSS, 'p {color:green}');
      expect(prefs.customCSSEnabled, false);
      expect(prefs.syncComicFiles, false);
      expect(prefs.syncAiApiKeys, false);
      expect(prefs.autoTranslateSelection, false);
      expect(ReadingData.enabled, isNot(contains(ReadingData.memories)));
      for (final k in ['enableJsForEpub', 'translateService', 'ttsService']) {
        expect(prefs.prefs.containsKey(k), false, reason: k);
      }
    }

    await web.client.uploadAsset('font', font, utf8.encode('synthetic font'));
    await web.client.uploadAsset('bgimg', paper, utf8.encode('synthetic paper'));
    await patch('reading', {
      'readStyle': '{"fontSize":1.65,"lineHeight":1.7}',
      'readTheme':
          '{"id":13,"backgroundColor":"FFF1E2D3","textColor":"FF16425A","backgroundImagePath":""}',
      'autoAdjustReadingTheme': false,
      'font': jsonEncode({'name': FontModel.cssFamilyForFileName(font)}),
      'bgimg': jsonEncode({
        'type': 'localFile',
        'path': sha256.convert(utf8.encode(paper)).toString(),
        'alignment': 'center'
      }),
      'codeHighlightTheme': 'github',
      'pageTurnStyle': 'slide',
      'pageCurlEnabled': true,
      'epubIsolatedExercises': true,
      'customCSS': 'p {color:green}',
    });
    await patch(
        'translation', {'translateTo': 'fr', 'translationRequirements': '保留专名'});
    await patch('appearance', {'themeMode': 'dark'});
    await patch('shelf', {'bookshelfListView': true});
    await patch('notes', {'notesLayout': 'journal'});
    await patch('comicPdf', {'comicDefaultWidth': 82});
    await patch('narration', {'ttsRate': .85});
    await start(phone);
    await pull(phone);
    verify(edited: false);
    stdout.writeln(
        'PASS phone reads shared styles, isolated exercises, shelf, notes, audio and translation without legacy grants');
    expect((await read('reading'))['pageCurlEnabled'], true);
    expect((await read('translation'))['translationRequirements'], '保留专名');
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, false);
    await patch('reading', {
      'readStyle': '{"fontSize":1.9,"lineHeight":1.7}',
      'pageTurnStyle': 'slide',
      'pageCurlEnabled': false,
      'epubIsolatedExercises': false,
    });
    // The Web editor supports a typed CSS switch. Unlike the
    // removed executable flag, both boolean values round-trip via the API.
    await patch('reading', {'customCSSEnabled': true});
    expect((await read('reading'))['customCSSEnabled'], isTrue);
    await patch('reading', {'customCSSEnabled': 1}, status: 400);
    await patch('reading', {'customCSSEnabled': false});
    expect((await read('reading'))['customCSSEnabled'], isFalse);
    for (final key in ['enableJsForEpub', 'syncComicFiles']) {
      await patch('reading', {key: true}, status: 400);
    }
    await patch('translation', {'autoTranslateSelection': true}, status: 400);
    await patch('translation', {'translateService': 'ai'}, status: 400);
    await patch(
        'translation', {'translateTo': 'de', 'translationRequirements': ''});
    await patch('appearance', {'themeMode': 'light'});
    await patch('shelf', {'bookshelfListView': false});
    await patch('notes', {'notesLayout': 'compact'});
    await patch('comicPdf', {'comicDefaultWidth': 89});
    await patch('narration', {'ttsRate': 1.15});
    await pull(phone);
    expect(prefs.bookStyle.fontSize, 1.65);
    expect(prefs.pageTurnStyle.name, 'curl');
    expect(prefs.epubIsolatedExercises, isTrue);
    expect(prefs.themeMode.name, 'light');
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, true);
    await pull(phone);
    verify(edited: true);
    await start(pc);
    await pull(pc);
    verify(edited: true);
    prefs.translationRequirements = '保留缩写';
    prefs.epubIsolatedExercises = true;
    await pull(pc);
    expect((await read('reading'))['epubIsolatedExercises'], true);
    expect((await read('translation'))['translationRequirements'], '保留缩写');
    await patch('reading', {'font': '{"name":"anxFont_abcdefabcdef"}'});
    await pull(pc);
    expect(FontModel.fromJson(prefs.prefs.getString('font')!).litePath, font);
    expect(jsonDecode((await read('reading'))['font'])['name'],
        'anxFont_abcdefabcdef');
    stdout.writeln(
        'PASS Web patches, paused group, reenable, fresh PC, native return edit and missing font kept local choice');
    final disagreement = HlcTimestamp(
        wallTimeMs: DateTime.now().millisecondsSinceEpoch,
        counter: 1,
        nodeId: phone.client.deviceId);
    await phone.client.putPreferenceGroup(
        'group_reading',
        {
          'version': 1,
          'entries': {
            'epubIsolatedExercises':
                ThoughtVersions.initial(disagreement, 'false').toJson(),
          },
        },
        disagreement.encode());
    await pull(pc);
    expect(prefs.epubIsolatedExercises, isFalse);
    await pull(pc);
    expect(prefs.epubIsolatedExercises, isFalse);
    final snapshot = await pc.client.getPreferenceGroup('group_reading');
    final register = snapshot['payload']['entries']['epubIsolatedExercises'];
    expect(ThoughtVersions.fromJson(register).pending, isTrue);
    await pc.client.logout();
    await prefs.clearCloudSyncSession();
    await expectLater(pc.client.getPreferenceGroup('group_reading'),
        throwsA(isA<CloudAuthRevokedException>()));
    expect(prefs.cloudSyncEnabled, false);
    expect(prefs.cloudSyncConfig['token'], null);
    expect(prefs.translationRequirements, '保留缩写');
    expect(await File(p.join(documentPath, 'bgimg', paper)).exists(), true);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test(
    'glossaries move phone → web → fresh desktop by book and target language',
    () async {
      final phone = await createDevice('Glossary-phone', 'android');
      final pc = await createDevice('Glossary-PC', 'windows');
      addTearDown(() => destroyDevice(phone));
      addTearDown(() => destroyDevice(pc));
      Future<void> start([_TestDevice? dev]) async {
        SharedPreferences.setMockInitialValues({});
        if (dev != null) {
          await LibraryWorkspace.scheduleCloud(dev.client.config);
        }
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      }

      addTearDown(() => start());
      const kind = ReadingData.glossaries;
      const zh = LangListEnum.simplifiedChinese;
      const en = LangListEnum.english;
      final a = 'md5:${'c' * 32}', b = 'md5:${'d' * 32}';
      Future<void> sync(_TestDevice dev) => ReadingDataSync(dev.metaStore).sync(
        account: ReadingData.account!,
        kind: kind,
        client: dev.client,
        device: dev.client.deviceId,
        onUploaded: () {},
        onApplied: () {},
      );
      final headers = {
        'Authorization': 'Bearer ${pc.client.token}',
        'Content-Type': 'application/json',
        'X-Anx-Library': pc.client.libraryId,
        'X-Anx-Generation': pc.client.generation,
      };
      final list = Uri.parse('$serverUrl/api/reading-data/glossaries');
      Uri endpoint(String key) =>
          Uri.parse('$list/${Uri.encodeComponent(key)}');
      Future<Map> web() async {
        final result = await http.get(list, headers: headers);
        expect(result.statusCode, 200);
        return {
          for (final item in jsonDecode(result.body)['items']) item['id']: item,
        };
      }

      await start(phone);
      await Prefs().saveBookGlossary(a, zh, {'Ferry': '渡口'});
      await Prefs().saveBookGlossary(a, en, {'渡口': 'Ferry'});
      await Prefs().saveBookGlossary(b, zh, {'Ferry': '渡船'});
      await Prefs().saveBookGlossary('5:/local-only.epub', zh, {'Ferry': '私人'});
      expect(ReadingData.enabled, contains(kind));
      expect(
        (await ReadingDataSync(phone.metaStore).localEdits(kind)),
        hasLength(3),
      );
      await sync(phone);
      final items = await web();
      expect(items[a]['data']['terms'], {'Ferry': '渡口'});
      expect(items['$a.en']['data']['terms'], {'渡口': 'Ferry'});
      expect(items[b]['data']['terms'], {'Ferry': '渡船'});
      expect(jsonEncode(items), isNot(contains('local-only')));
      expect(jsonEncode(items), isNot(contains('私人')));
      expect(
        (await http.put(
          endpoint(a),
          headers: {...headers, 'x-anx-item-revision': items[a]['revision']},
          body: jsonEncode({
            'data': {
              'terms': {'Ferry': '渡轮'},
            },
          }),
        )).statusCode,
        200,
      );
      expect(
        (await http.delete(
          endpoint('$a.en'),
          headers: {
            ...headers,
            'x-anx-item-revision': items['$a.en']['revision'],
          },
        )).statusCode,
        200,
      );
      await sync(phone);
      expect(Prefs().bookGlossary(a, zh), '{"Ferry":"渡轮"}');
      expect(Prefs().bookGlossary(a, en), isNull);
      expect(Prefs().bookGlossary(b, zh), '{"Ferry":"渡船"}');
      await start(pc);
      expect(Prefs().bookGlossary(a, zh), isNull);
      await sync(pc);
      expect(Prefs().bookGlossary(a, zh), '{"Ferry":"渡轮"}');
      expect(Prefs().bookGlossary(a, en), isNull);
      expect(Prefs().bookGlossary(b, zh), '{"Ferry":"渡船"}');
      await Prefs().saveBookGlossary(b, zh, {});
      await sync(pc);
      expect((await web()).containsKey(b), isFalse);
      expect((await web())[a]['data']['terms'], {'Ferry': '渡轮'});
      await sync(pc);
      expect(await ReadingDataSync(pc.metaStore).localEdits(kind), isEmpty);
    },
  );

  test(
      'Web edits require fresh skill consent on native sync and conflict review',
      () async {
    final phone = await createDevice('Skill-phone', 'android');
    addTearDown(() => destroyDevice(phone));
    final web = await createDevice('Skill-web', 'web');
    addTearDown(() => destroyDevice(web));
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(phone.client.config);
    Future<void> restart() async {
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    }

    await restart();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await restart();
    });
    const kind = ReadingData.skills;
    final data = ReadingDataSync(phone.metaStore);
    Future<void> sync() => data.sync(
          account: ReadingData.account!,
          kind: kind,
          client: phone.client,
          device: phone.client.deviceId,
          onUploaded: () {},
          onApplied: () {},
        );
    const original = (name: 'Find examples', body: 'Find the first example');
    await CompanionCatalog.save(skill: true, draft: original);
    final id = CompanionCatalog.items(skill: true).single.id;
    final query = {'skill': id};
    final before = LoadReadingSkill();
    expect(before.run(query)['method'], original.body);
    await sync();
    final list = Uri.parse('$serverUrl/api/reading-data/skills');
    final url = Uri.parse('$list/$id');
    final headers = {
      'Authorization': 'Bearer ${web.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': web.client.libraryId,
      'X-Anx-Generation': web.client.generation,
    };
    Future<Map?> visible() async {
      final response = await http.get(list, headers: headers);
      expect(response.statusCode, 200);
      return (jsonDecode(response.body)['items'] as List)
          .whereType<Map>()
          .where((m) => m['id'] == id)
          .firstOrNull;
    }

    Future<void> edit(String? body) async {
      final current = await visible();
      final seen = {
        ...headers,
        if (current != null)
          'x-anx-item-revision': current['revision'] as String,
      };
      final response = body == null
          ? await http.delete(url, headers: seen)
          : await http.put(url,
              headers: seen,
              body: jsonEncode({
                'data': {'name': original.name, 'body': body}
              }));
      expect(response.statusCode, 200, reason: response.body);
    }

    CatalogItem item() => CompanionCatalog.items(skill: true)
        .singleWhere((skill) => skill.id == id);
    expect((await visible())!['data'],
        {'name': original.name, 'body': original.body});
    final stale = item();
    const revised = 'Compare the examples';
    await edit(revised);
    await sync();
    await restart();
    expect(item().body, revised);
    expect(item().previous, original);
    expect(item().enabled, isFalse);
    expect(CompanionCatalog.skillNames, isNot(contains(original.name)));
    expect(() => before.run(query), throwsStateError);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
    await expectLater(stale.setEnabled(true), throwsStateError);
    await item().setEnabled(true);
    expect(LoadReadingSkill().run(query)['method'], revised);
    expect(await data.localEdits(kind), isEmpty);
    await edit(revised);
    await sync();
    expect(item().previous, original);
    expect(LoadReadingSkill().run(query)['method'], revised);

    // Independent edits stay separate until the reader chooses a version.
    const local = (name: 'Find examples', body: 'Local revision');
    await CompanionCatalog.save(skill: true, original: item(), draft: local);
    const remote = 'Independent Web revision';
    await edit(remote);
    await sync();
    final conflict = (await data.pending()).singleWhere((e) => e.id == id);
    expect(LoadReadingSkill().run(query)['method'], local.body);
    final other = conflict.versions.heads.values
        .whereType<String>()
        .singleWhere((v) => jsonDecode(v)['body'] == remote);
    await data.resolve(conflict, other);
    expect(item().body, remote);
    expect(item().enabled, isFalse);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
    await item().setEnabled(true);
    await sync();
    final last = LoadReadingSkill();
    expect(last.run(query)['method'], remote);
    final deleted = item();
    await edit(null);
    await sync();
    expect(CompanionCatalog.items(skill: true).any((e) => e.id == id), isFalse);
    expect(() => last.run(query), throwsStateError);
    await expectLater(deleted.setEnabled(true), throwsStateError);
    await edit(remote);
    await sync();
    expect(item().enabled, isFalse);
    expect(item().previous, isNull);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
  });

  test('both reading-data interfaces reject unreadable rows before publishing',
      () async {
    final peer = await createDevice('Second-reader', 'windows');
    addTearDown(() => destroyDevice(peer));
    final dev = await createDevice('Record-contract', 'android');
    addTearDown(() => destroyDevice(dev));
    final headers = {
      'Authorization': 'Bearer ${dev.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': dev.client.libraryId,
      'X-Anx-Generation': dev.client.generation
    };
    for (final (kind, id, data) in [
      (ReadingData.glossaries, 'md5:${'b' * 32}.en', {'terms': {'渡口': 'ferry'}}),
      (ReadingData.roles, 'r', {'name': 'Reader', 'body': 'Instructions'}),
      (ReadingData.skills, 's', {'name': 'Inspect', 'body': 'Ask questions'}),
      (
        ReadingData.memories,
        '1234567890123456',
        {
          'text': 'examples first',
          'tags': ['math']
        }
      ),
      (
        ReadingData.replacements,
        'replace1',
        {
          'find': 'a',
          'replacement': 'b',
          'book': null,
          'regex': false,
          'translation': false
        }
      ),
      (
        ReadingData.chapters,
        'user1',
        {
          'id': 'user1',
          'name': 'Chapter',
          'pattern': 'Chapter',
          'samples': ['Chapter 1'],
          'caseSensitive': false,
          'multiLine': true,
          'isBuiltin': false
        }
      ),
      (
        ReadingData.corrections,
        '${'a' * 64}/1',
        {
          'lines': [
            {
              'text': 'abc',
              'box': [0.0, 0.0, 1.0, 1.0]
            }
          ]
        }
      ),
    ]) {
      Future<http.Response> write(Map payload) => http.put(
          Uri.parse(
              '$serverUrl/api/reading-data/${kind.name}/${Uri.encodeComponent(id)}'),
          headers: headers,
          body: jsonEncode({'data': payload}));
      final ok = await write(data);
      expect(ok.statusCode, 200, reason: ok.body);
      final doc = await dev.client.getReadingData(kind.name);
      final head = doc['records'][id]['heads'] as Map;
      kind.validate(id, head.values.single);
      expect(head.values.single, jsonEncode(data));
      expect((await write({'pattern': 'invalid', 'enabled': true})).statusCode,
          400);
      head[head.keys.single] =
          jsonEncode({'name': 'a\nb', 'body': 'not canonical'});
      final invalid = await http.put(
          Uri.parse('$serverUrl/api/sync/reading-data/${kind.name}'),
          headers: headers,
          body: jsonEncode(doc));
      expect(invalid.statusCode, 400);
      final preserved = await dev.client.getReadingData(kind.name);
      expect((preserved['records'][id]['heads'] as Map).values.single,
          jsonEncode(data));

      final list = Uri.parse('$serverUrl/api/reading-data/${kind.name}');
      final url = Uri.parse('$list/${Uri.encodeComponent(id)}');
      Future<Map?> visible() async {
        final response = await http.get(list, headers: headers);
        expect(response.statusCode, 200);
        return (jsonDecode(response.body)['items'] as List)
            .whereType<Map>()
            .where((m) => m['id'] == id)
            .firstOrNull;
      }

      Future<ThoughtVersions> readNative() async {
        final raw = await peer.client.getReadingData(kind.name);
        return ThoughtVersions.fromJson(raw['records'][id]);
      }

      var counter = 0;
      Future<void> putNative(ThoughtVersions base, Map? value) async {
        final stamp = HlcTimestamp(
            wallTimeMs: DateTime.now().millisecondsSinceEpoch,
            counter: ++counter,
            nodeId: peer.client.deviceId);
        final next =
            base.write(stamp, value == null ? null : jsonEncode(value));
        await peer.client.putReadingData(kind.name, {
          'version': 1,
          'kind': kind.name,
          'records': {id: next.toJson()}
        });
      }

      final updated = <String, dynamic>{...data};
      switch (kind) {
        case ReadingData.roles:
        case ReadingData.skills:
          updated['body'] = 'updated body';
        case ReadingData.glossaries:
          updated['terms'] = {'渡口': 'crossing'};
        case ReadingData.memories:
          updated['text'] = 'updated memory';
        case ReadingData.replacements:
          updated['replacement'] = 'word';
          updated['book'] = 'a' * 64;
        case ReadingData.chapters:
          updated['name'] = 'Volume';
        case ReadingData.corrections:
          updated['lines'] = [
            {
              'text': 'fixed',
              'box': [0.0, 0.0, 1.0, 1.0]
            }
          ];
      }
      final initial = (await visible())!;
      Map<String, String> seen(Map item) =>
          {...headers, 'x-anx-item-revision': item['revision']};
      await putNative(await readNative(), updated);
      final edited = (await visible())!;
      expect(edited['data'], updated, reason: kind.name);
      expect((await http.delete(url, headers: seen(initial))).statusCode, 409);
      expect(
          (await http.put(url,
                  headers: seen(initial), body: jsonEncode({'data': data})))
              .statusCode,
          409);
      expect(
          (await http.put(url,
                  headers: seen(edited), body: jsonEncode({'data': data})))
              .statusCode,
          200);
      expect((await readNative()).visible, jsonEncode(data));
      expect(
          (await http.delete(url, headers: seen((await visible())!)))
              .statusCode,
          200);
      expect((await readNative()).deleted, isTrue);
      await putNative(await readNative(), updated);
      expect((await visible())!['data'], updated);
      await putNative(await readNative(), null);
      expect(await visible(), isNull);
      expect((await write(data)).statusCode, 200);
      final offline = await readNative();
      expect(
          (await http.delete(url, headers: seen((await visible())!)))
              .statusCode,
          200);
      await putNative(offline, updated);
      final conflict = (await visible())!;
      expect(conflict['hasConflict'], isTrue);
      expect((await readNative()).heads.values,
          unorderedEquals([null, jsonEncode(updated)]));
      expect((await http.delete(url, headers: seen(conflict))).statusCode, 409);
      expect((await write(data)).statusCode, 409);
      await putNative(await readNative(), updated);
      expect((await visible())!['hasConflict'], false);
      expect((await visible())!['data'], updated);
    }
  });

  test(
      'cloud chat restores real cached images, tools, tags and the selected branch',
      () async {
    final dev = await createDevice('Device-original', 'android');
    final peer = await createDevice('Device-return', 'windows');
    addTearDown(() => destroyDevice(dev));
    addTearDown(() => destroyDevice(peer));
    testDocumentsPathOverride = dev.rootDir.path;
    testCacheDirOverride = Directory(p.join(dev.rootDir.path, 'cache'))
      ..createSync();
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(dev.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    final image = File('assets/images/bgimg/bg1.jpg').readAsBytesSync();
    final digest = sha256.convert(image).toString().substring(0, 16);
    final file = File(p.join(
        await getAnxDocumentsPath(), 'ai_history_images', 'img_$digest.jpg'));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(image);
    final entry = AiChatHistoryEntry.fromSyncJson({
      'id': 'album',
      'updatedAt': 100,
      'createdAt': 100,
      'completed': true,
      'generatedTags': ['看图'],
      'messageParents': {'2': 0},
      'messages': [
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'text', 'content': '这张图的寓意？'},
              {'type': 'image', 'data': 'anx-img-cache://img_$digest.jpg'}
            ]
          }
        },
        {
          'type': 'ai',
          'content':
              "<tool-step name='notes' output='HIDDEN'/><reply text='First'/>"
        },
        {'type': 'ai', 'content': 'Alternative', 'reasoningContent': 'HIDDEN'},
      ]
    });
    await AiHistoryStore.replaceAllHistory([entry]);
    Future<void> sync() async {
      await SyncOptionalModules.syncAiHistory(
          client: dev.client,
          metaStore: dev.metaStore,
          localDeviceId: dev.client.deviceId,
          localBookIdToKey: {},
          bookKeyToLocalId: {});
    }

    await sync();
    final headers = {
      'Authorization': 'Bearer ${peer.client.token}',
      'X-Anx-Library': peer.client.libraryId,
      'X-Anx-Generation': peer.client.generation,
      'Content-Type': 'application/json'
    };
    final url = Uri.parse('$serverUrl/api/ai/sessions');
    Future<Map> latest() async =>
        jsonDecode((await http.get(url, headers: headers)).body)['sessions']
            .single;
    final web = await latest();
    expect(web['readOnly'], false);
    expect(web['leaves'], [1, 2]);
    expect(jsonEncode(web), isNot(contains('HIDDEN')));
    expect(jsonEncode(web), isNot(contains(base64Encode(image))));
    expect(web['messages'][0]['content'], '这张图的寓意？');
    expect(web['messages'][1]['content'], 'First');
    final ref = web['messages'][0]['images'].single as Map;
    final path = Uri.parse('$serverUrl/api/ai/attachment').replace(
        queryParameters: {
          for (final e in ref.entries) e.key.toString(): e.value.toString()
        });
    final preview = await http.get(path, headers: headers);
    expect(preview.statusCode, 200);
    expect(preview.bodyBytes, image);
    final saved = await http.put(Uri.parse('$url/album'),
        headers: headers,
        body: jsonEncode({
          ...web,
          'customTags': ['#看图', '细读', '看图'],
          'continueFrom': 1,
          'messages': [
            ...web['messages'],
            {
              'id': 'follow',
              'role': 'user',
              'content': '追问第一条',
              'timestampMs': 12345
            },
            {'id': 'last', 'role': 'assistant', 'content': 'Answer'}
          ]
        }));
    expect(saved.statusCode, 200, reason: saved.body);
    expect((await http.get(path, headers: headers)).statusCode, 409);
    await sync();
    await sync();
    final reread = AiChatHistoryEntry.fromSyncJson(
        (await peer.client.getAiHistory())['conversations'].single);
    expect(reread.messages.length, 5);
    expect(reread.messages.last.contentAsString, 'Answer');
    expect(reread.tags, ['看图', '细读']);
    expect(reread.sentAt.values, contains(12345));
    final i = reread.messages.indexWhere((m) => m.contentAsString == '追问第一条');
    expect(reread.messages[reread.messageParents[i] ?? i - 1].contentAsString,
        contains('First'));
    expect(jsonEncode(reread.toJson()), contains(base64Encode(image)));
    expect(reread.messageVersions.first, entry.messageVersions.first);
    final result=await latest();
    expect(result['messages'], hasLength(5));
    expect((await http.delete(Uri.parse('$url/album?revision=${result['revision']}'),headers:headers)).statusCode,200);
  });

  test('web edits and identical alternatives keep their path across two native caches', () async {
    final a = await createDevice('Device-branch-A', 'android');
    final b = await createDevice('Device-branch-B', 'windows');
    addTearDown(() => destroyDevice(a));
    addTearDown(() => destroyDevice(b));
    final headers = {
      'Authorization': 'Bearer ${a.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': a.client.libraryId,
      'X-Anx-Generation': a.client.generation
    };
    final url = Uri.parse('$serverUrl/api/ai/sessions');
    const id = 'equal-alternatives';
    Future<Map> put(Map doc) async {
      final result = await http.put(Uri.parse('$url/$id'),
          headers: headers, body: jsonEncode(doc));
      expect(result.statusCode, 200, reason: result.body);
      return jsonDecode(result.body)['session'];
    }

    Future<Map> latest() async {
      final result = await http.get(url, headers: headers);
      return (jsonDecode(result.body)['sessions'] as List)
          .singleWhere((s) => s['id'] == id);
    }

    final caches = <_TestDevice, List<AiChatHistoryEntry>>{a: [], b: []};
    Future<AiChatHistoryEntry> sync(_TestDevice dev) async {
      await SyncOptionalModules.syncAiHistory(
        client: dev.client,
        metaStore: dev.metaStore,
        localDeviceId: dev.client.deviceId,
        localBookIdToKey: {},
        bookKeyToLocalId: {},
        readLocalHistory: () async => caches[dev]!,
        replaceLocalHistory: (entries) async => caches[dev] = entries,
      );
      return caches[dev]!.singleWhere((e) => e.id == id);
    }

    final initial = await put({
      'title': 'Same words',
      'messages': [
        {'role': 'user', 'content': 'Question', 'id': 'q'},
        {
          'role': 'assistant',
          'content': 'Answer',
          'id': 'a',
          'citations': [
            {'index': 1, 'excerpt': 'first source'}
          ]
        },
        {'role': 'user', 'content': 'Follow-up', 'id': 'q2'},
        {'role': 'assistant', 'content': 'Final', 'id': 'a2'},
      ],
    });
    expect(initial['messages'], hasLength(4));
    await sync(a);
    await sync(b);
    final current = await latest();
    final edited = await put({
      ...current,
      'editMessageId': 'q',
      'continueFrom': 3,
      'messages': [
        ...current['messages'],
        {'role': 'user', 'content': 'Question', 'id': 'q3'},
      ],
    });
    final next = await put({
      ...edited,
      'continueFrom': 4,
      'messages': [
        ...edited['messages'],
        {
          'role': 'assistant',
          'content': 'Answer',
          'id': 'a3',
          'citations': [
            {'index': 1, 'excerpt': 'second source'}
          ]
        },
      ]
    });
    expect(next['activeTip'], 5);
    final one = await sync(a);
    final two = await sync(b);
    for (final entry in [one, two]) {
      expect(entry.messages, hasLength(6));
      expect(entry.messageVersions.toSet(), hasLength(6));
      expect(entry.branchTips, hasLength(2));
      expect(entry.selectedPath, hasLength(2));
      expect(entry.branchIds, hasLength(1));
      expect(entry.messages[entry.activeTip!].contentAsString, 'Answer');
    }
    final chosen = two.branchTips.singleWhere((i) => i != two.activeTip);
    caches[b] = [
      for (final entry in caches[b]!)
        if (entry.id == id)
          entry.copyWith(activeTip: chosen, fieldUpdates: {
            ...entry.fieldUpdates,
            'activeTip': entry.fieldUpdates['activeTip']! + 1
          })
        else
          entry,
    ];
    await sync(b);
    final reopened = await sync(a);
    expect(reopened.selectedPath, hasLength(4));
    expect(reopened.messages[reopened.activeTip!].contentAsString, 'Final');
    final web = await latest();
    expect(web['messages'][web['activeTip']]['id'], 'a2');
    expect(web['messages'], hasLength(6));
    for (final pair in [('a', 'first source'), ('a3', 'second source')]) {
      final message = web['messages'].singleWhere((m) => m['id'] == pair.$1);
      expect(message['citations'].single['excerpt'], pair.$2);
    }
    final removed = await http.delete(
        Uri.parse('$url/$id?revision=${web['revision']}'),
        headers: headers);
    expect(removed.statusCode, 200);
    final bundle = await a.client.getAiHistory();
    expect(bundle['deletedMessages'][id],
        unorderedEquals(reopened.messageVersions));
  });

  test('a phone keeps its pending rename through a live web reply and retry',
      () async {
    final (hub, url) = await startServer('live-chat');
    addTearDown(() => stopCloudTestServer(hub));
    final phone = await createDevice('Phone-rename', 'android', baseUrl: url);
    addTearDown(() => destroyDevice(phone));
    testDocumentsPathOverride = phone.rootDir.path;
    testCacheDirOverride = Directory(p.join(phone.rootDir.path, 'cache'))
      ..createSync();
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(phone.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    final entered = Completer<void>(), release = Completer<void>();
    final model = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await model.close(force: true);
    });
    var calls = 0;
    model.listen((req) async {
      await req.drain();
      calls++;
      if (!entered.isCompleted) entered.complete();
      await release.future;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': 'One answer'}
          }
        ]
      }));
      await req.response.close();
    });
    final headers = {
      'Authorization': 'Bearer ${phone.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': phone.client.libraryId,
      'X-Anx-Generation': phone.client.generation
    };
    Uri endpoint(String path) => Uri.parse('$url/api/$path');
    Future<void> put(String path, Map body) async {
      final result = await http.put(endpoint(path),
          headers: headers, body: jsonEncode(body));
      expect(result.statusCode, 200, reason: result.body);
    }

    Future<Map> latest() async {
      final result = await http.get(endpoint('ai/sessions'), headers: headers);
      return (jsonDecode(utf8.decode(result.bodyBytes))['sessions'] as List)
          .single as Map;
    }

    var uploads = 0;
    Future<void> sync() async {
      await SyncOptionalModules.syncAiHistory(
          client: phone.client,
          metaStore: phone.metaStore,
          localDeviceId: phone.client.deviceId,
          onUploaded: () => uploads++,
          localBookIdToKey: {},
          bookKeyToLocalId: {});
    }

    await put('services/config', {
      'ai': {
        'activeProviderId': 'fixture',
        'providers': [
          {
            'id': 'fixture',
            'model': 'sample',
            'name': 'sample',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${model.port}/v1'
          }
        ]
      }
    });
    const question = {'id': 'question', 'role': 'user', 'content': 'Question'};
    await put('ai/sessions/rename', {
      'title': 'Before',
      'messages': [question]
    });
    await sync();
    final initial = await latest();
    final before = uploads;
    final pending = http.post(endpoint('ai/chat/stream'),
        headers: headers,
        body: jsonEncode({
          'sessionId': 'rename',
          'revision': initial['revision'],
          'messages': [question]
        }));
    await entered.future.timeout(const Duration(seconds: 5));
    await AiHistoryStore.renameEntry('rename', 'Phone title');
    await expectLater(
        sync(),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 409)));
    expect(uploads, before);
    expect((await AiHistoryStore.readHistory()).single.customTitle, 'Phone title');
    expect((await latest())['revision'], initial['revision']);
    release.complete();
    expect((await pending).body, contains('event: done'));
    await sync();
    expect(uploads, before + 1);
    final saved = await latest();
    expect(saved['customTitle'], 'Phone title');
    expect(saved['messages'], hasLength(2));
    expect(saved['messages'].last['content'], 'One answer');
    final local = (await AiHistoryStore.readHistory()).single;
    expect(local.customTitle, 'Phone title');
    expect(local.messages.last.contentAsString, 'One answer');
    expect(calls, 1);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('web → native → web: append, compress and delete without losing history',
      () async {
    final dev = await createDevice('Device-chat', 'android');
    addTearDown(() => destroyDevice(dev));
    final headers = {
      'Authorization': 'Bearer ${dev.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': dev.client.libraryId,
      'X-Anx-Generation': dev.client.generation
    };
    final uri = Uri.parse('$serverUrl/api/ai/sessions/fixture-chat');
    Future<http.Response> put(Map<String, dynamic> data) =>
        http.put(uri, headers: headers, body: jsonEncode(data));
    Future<Map<String, dynamic>> latest() async {
      final result = await http.get(Uri.parse('$serverUrl/api/ai/sessions'),
          headers: headers);
      return (jsonDecode(result.body)['sessions'] as List).single
          as Map<String, dynamic>;
    }

    final first = await put({
      'title': 'Example',
      'roleId': 'scholar',
      'messages': [
        {'role': 'user', 'id': 'm1', 'content': 'What happened?'},
        {
          'role': 'assistant',
          'id': 'm2',
          'content': 'There was rain.',
          'citations': [
            {'index': 1}
          ]
        },
        {'role': 'user', 'id': 'm3', 'content': 'How long?'}
      ]
    });
    expect(first.statusCode, 200, reason: first.body);
    final original = await latest();
    final stale = await dev.client.getAiHistory();
    final compacted = await put({
      ...original,
      'contextSummary': {'throughId': 'm2', 'text': 'Weather'}
    });
    expect(compacted.statusCode, 200, reason: compacted.body);
    expect((await put(original)).statusCode, 409);
    expect((await put({...await latest(), 'messages': []})).statusCode, 409);
    final stalePush = await http.put(
        Uri.parse('$serverUrl/api/sync/ai-history'),
        headers: headers,
        body: jsonEncode({...stale, 'baseRevision': stale['revision']}));
    expect(stalePush.statusCode, 409);
    final current = await dev.client.getAiHistory();
    final conversation = (current['conversations'] as List).single as Map;
    final shortened =
        await http.put(Uri.parse('$serverUrl/api/sync/ai-history'),
            headers: headers,
            body: jsonEncode({
              ...current,
              'baseRevision': current['revision'],
              'conversations': [
                {...conversation, 'messages': []}
              ]
            }));
    expect(shortened.statusCode, 409);
    expect((await latest())['messages'], hasLength(3));
    testDocumentsPathOverride = dev.rootDir.path;
    testCacheDirOverride = Directory(p.join(dev.rootDir.path, 'cache'))
      ..createSync();
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(dev.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    Future<void> sync() async {
      await SyncOptionalModules.syncAiHistory(
          client: dev.client,
          metaStore: dev.metaStore,
          localDeviceId: dev.client.deviceId,
          localBookIdToKey: {},
          bookKeyToLocalId: {});
    }

    await sync();
    var history = await AiHistoryStore.readHistory();
    final role = SessionRole(history.single.id);
    expect(role.selection, 'scholar');
    await role.select('critical');
    await sync();
    expect((await latest())['roleId'], 'critical');
    await role.select(null);
    await sync();
    expect((await latest())['roleId'], '');
    final doc = history.single.toJson();
    expect(doc['messages'], hasLength(3));
    history = [
      AiChatHistoryEntry.fromSyncJson({
        ...doc,
        'updatedAt': doc['updatedAt'] + 1,
        'completed': true,
        'messages': [
          ...doc['messages'],
          {'type': 'ai', 'content': 'Two days.'}
        ]
      })
    ];
    await AiHistoryStore.replaceAllHistory(history);
    await sync();
    final reply = await latest();
    expect(reply['messages'], hasLength(4));
    expect(reply['messages'][1]['citations'], hasLength(1));
    expect(reply['messages'][3]['content'], 'Two days.');
    expect(reply['contextSummary']['text'], 'Weather');
    expect(
        (await http.delete(
                uri.replace(queryParameters: {
                  'revision': original['revision'].toString()
                }),
                headers: headers))
            .statusCode,
        409);
    expect(
        (await http.delete(
                uri.replace(queryParameters: {
                  'revision': reply['revision'].toString()
                }),
                headers: headers))
            .statusCode,
        200);
    expect((await put(reply)).statusCode, 409);
    await sync();
    expect(await AiHistoryStore.readHistory(), isEmpty);
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    final deletion = await dev.client.getAiHistory();
    final known = deletion['deletedMessages']['fixture-chat'] as List;
    expect(known, unorderedEquals(history.single.messageVersions));
    await dev.client.putAiHistory({
      'baseRevision': deletion['revision'],
      'conversations': [],
      'ordinaryClears': {
        'prev': ['v1']
      }
    });
    final updated = await dev.client.getAiHistory();
    await dev.client.putAiHistory({
      'baseRevision': updated['revision'],
      'conversations': [],
      'ordinaryClears': {
        'prev': ['v2']
      }
    });
    final preserved = await dev.client.getAiHistory();
    expect(
        preserved['deletedMessages']['fixture-chat'], unorderedEquals(known));
    expect(preserved['ordinaryClears']['prev'], unorderedEquals(['v1', 'v2']));
    expect((await dev.client.getAiHistory())['conversations'], isEmpty);

    // Reconnect a different replica that actually wrote another turn while
    // offline. Suppressing every pending review would lose this turn.
    final offlineDoc = history.single.toJson();
    const later = 'Offline thought after deletion';
    final offline = AiChatHistoryEntry.fromSyncJson({
      ...offlineDoc,
      'updatedAt': offlineDoc['updatedAt'] + 10,
      'messages': [
        ...offlineDoc['messages'],
        {'type': 'ai', 'content': later},
      ]
    });
    final extraDevice = await createDevice('Device-offline-chat', 'windows');
    addTearDown(() => destroyDevice(extraDevice));
    testDocumentsPathOverride = extraDevice.rootDir.path;
    testCacheDirOverride = Directory(p.join(extraDevice.rootDir.path, 'cache'))
      ..createSync();
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.scheduleCloud(extraDevice.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await AiHistoryStore.replaceAllHistory([offline]);
    await SyncOptionalModules.syncAiHistory(
        client: extraDevice.client,
        metaStore: extraDevice.metaStore,
        localDeviceId: extraDevice.client.deviceId,
        localBookIdToKey: {},
        bookKeyToLocalId: {});
    expect(await AiHistoryStore.readHistory(), isEmpty);
    expect(
        jsonEncode((await AiHistoryStore.readPendingReviews()).single.toJson()),
        contains(later));
    expect((await dev.client.getAiHistory())['conversations'], isEmpty);

    // Cleanup of a different (earlier) revision is never permission to
    // remove a new message, even if a partial replica omits the transcript.
    final cleanupUri = Uri.parse('$serverUrl/api/ai/sessions/cleanup');
    expect(
        (await http.put(cleanupUri,
                headers: headers,
                body: jsonEncode({
                  'title': 'Cleanup test',
                  'messages': [
                    {'role': 'user', 'id': 'q', 'content': 'Newer version'},
                    {
                      'role': 'assistant',
                      'id': 'answer',
                      'content': 'Newer reply'
                    }
                  ]
                })))
            .statusCode,
        200);
    final cleanupBundle = await dev.client.getAiHistory();
    final live =
        AiChatHistoryEntry.fromSyncJson(cleanupBundle['conversations'].single);
    Future<void> cleanVersion(String version) async {
      final cloud = await dev.client.getAiHistory();
      await dev.client.putAiHistory({
        'baseRevision': cloud['revision'],
        'conversations': [],
        'ordinaryClears': {
          'cleanup': [version]
        },
      });
    }

    await cleanVersion('obsolete');
    expect((await dev.client.getAiHistory())['conversations'], hasLength(1));
    // A reply written entirely by Web has never been re-serialized by Flutter.
    await cleanVersion(live.cleanupVersion);
    expect((await dev.client.getAiHistory())['conversations'], isEmpty);
  });

  test(
      '1. Empty-client first pull, progress round-trip, and ProgressJumpNotice',
      () async {
    final android = await createDevice('Pixel-9', 'android');
    final windows = await createDevice('ThinkPad-X1', 'windows');
    try {
      // Seed 1 book + cover on Android.
      final bookBytes = utf8.encode('FAKE-EPUB-CONTENT-BOOK-1');
      final bookMd5 = md5.convert(bookBytes).toString();
      final coverBytes = [
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        1,
        2,
        3
      ];
      await File(p.join(android.rootDir.path, 'file', 'dune.epub'))
          .writeAsBytes(bookBytes);
      await File(p.join(android.rootDir.path, 'cover', 'dune.png'))
          .writeAsBytes(coverBytes);

      final now = DateTime.now().toUtc().toIso8601String();
      await android.db.insert('tb_books', {
        'title': 'Dune',
        'cover_path': 'cover/dune.png',
        'file_path': 'file/dune.epub',
        'last_read_position': 'epubcfi(/6/6!/4/2/1:0)',
        'reading_percentage': 0.35,
        'author': 'Frank Herbert',
        'is_deleted': 0,
        'description': 'Arrakis',
        'rating': 5.0,
        'group_id': 0,
        'file_md5': bookMd5,
        'create_time': now,
        'update_time': now,
      });

      final r1 = await android.sync();
      expect(r1.success, isTrue);
      expect(r1.remotePushed, isTrue);
      expect(r1.booksUploaded, 1);
      expect(r1.coversUploaded, 1);

      // Fresh empty Windows client pulls full library + cover automatically,
      // while keeping the book file on-demand (not downloaded yet).
      final r2 = await windows.sync();
      expect(r2.success, isTrue);
      expect(r2.localDbChanged, isTrue);
      expect(r2.coversDownloaded, 1);

      final winBooks = await windows.db.query('tb_books');
      expect(winBooks.length, 1);
      expect(winBooks.first['title'], 'Dune');
      expect(winBooks.first['reading_percentage'], closeTo(0.35, 1e-6));
      expect(
        File(p.join(windows.rootDir.path, 'cover', 'dune.png')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(windows.rootDir.path, 'file', 'dune.epub')).existsSync(),
        isFalse,
        reason: 'Book file must remain on-demand until explicitly downloaded',
      );

      // Windows advances reading progress to 72% and syncs.
      await windows.db.update(
        'tb_books',
        {
          'last_read_position': 'epubcfi(/6/14!/4/8/1:0)',
          'reading_percentage': 0.72,
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [winBooks.first['id']],
      );
      final r3 = await windows.sync();
      expect(r3.success, isTrue);
      expect(r3.remotePushed, isTrue);

      // Android syncs and receives the updated 72% progress + ProgressJumpNotice.
      final r4 = await android.sync();
      expect(r4.success, isTrue);
      expect(r4.localDbChanged, isTrue);

      final andBooks = await android.db.query('tb_books');
      expect(andBooks.first['reading_percentage'], closeTo(0.72, 1e-6));
      expect(andBooks.first['last_read_position'], 'epubcfi(/6/14!/4/8/1:0)');

      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: bookMd5,
        filePath: 'file/dune.epub',
        title: 'Dune',
      );
      final notice = await android.metaStore.takeProgressNotice(bookKey);
      expect(notice, isNotNull);
      expect(notice!.previousPercentage, closeTo(0.35, 1e-6));
      expect(notice.syncedPercentage, closeTo(0.72, 1e-6));
      // Replacement paths are unique even when selecting a previously used
      // image. Metadata and image must reach a second client together.
      final previous = (await android.client.listBooks()).single;
      final changed = utf8.encode('synthetic new cover');
      for (final (name, image) in [
        ('edited.png', changed),
        ('restored.png', coverBytes)
      ]) {
        await File(p.join(android.rootDir.path, 'cover', name))
            .writeAsBytes(image);
        await android.db.update('tb_books', {'cover_path': 'cover/$name'},
            where: 'file_md5=?', whereArgs: [bookMd5]);
        final sent = await android.sync();
        expect(sent.success, isTrue, reason: sent.errorMessage);
        final cloud = (await android.client.listBooks()).single;
        expect(cloud.blob.coverSha256, sha256.convert(image).toString());
        expect(cloud.record.coverPath, 'cover/$name');
        final received = await windows.sync();
        expect(received.success, isTrue, reason: received.errorMessage);
        expect(
            await File(p.join(windows.rootDir.path, 'cover', name))
                .readAsBytes(),
            image);
        expect(
            (await windows.db.query('tb_books')).single['reading_percentage'],
            closeTo(0.72, 1e-6));
        if (name == 'edited.png') {
          final stale = await windows.client.push(CloudPushRequest(
              idempotencyKey: 'stale-cover',
              books: [previous.record],
              bookCoverSha256s: {bookKey: previous.blob.coverSha256!}));
          expect(stale.mergedBooks, isNotEmpty);
          expect((await android.client.listBooks()).single.blob.coverSha256,
              cloud.blob.coverSha256);
        }
      }
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
    }
  });

  test('2. Real-time SSE event pushed from Web API triggers instant pull',
      () async {
    final android = await createDevice('Pixel-SSE', 'android');
    final webSim = await createDevice('Chrome-Web', 'web');
    CloudSseSubscription? sub;
    try {
      await android.sync();
      final initialSeq = int.tryParse(
              await android.metaStore.getKv(CloudSyncEngine.kvLastSeq) ?? '') ??
          0;

      final eventCompleter = Completer<CloudSseEvent>();
      sub = android.client.subscribeEvents(
        since: initialSeq,
        onEvent: (event) {
          if (!eventCompleter.isCompleted) eventCompleter.complete(event);
        },
      );
      // Allow SSE handshake to attach.
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // Simulate Web Reader PATCH /api/books/<bookKey>/progress.
      final books = await webSim.client.listBooks();
      expect(books, isNotEmpty);
      final targetKey = books.first.record.bookKey;

      final patchRes = await http.patch(
        Uri.parse(
          '$serverUrl/api/books/${Uri.encodeComponent(targetKey)}/progress',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'X-Anx-Library': webSim.client.libraryId,
          'X-Anx-Generation': webSim.client.generation,
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'lastReadPosition': 'epubcfi(/6/18!/4/2/1:0)',
          'readingPercentage': 0.88,
        }),
      );
      expect(patchRes.statusCode, 200);

      final sseEvent =
          await eventCompleter.future.timeout(const Duration(seconds: 5));
      expect(sseEvent.sourceDevice, webSim.client.deviceId);
      expect(sseEvent.changes.first['bookKey'], targetKey);

      final syncRes =
          await android.sync(syncBookBlobs: false, syncCovers: false);
      expect(syncRes.success, isTrue);
      final rows = await android.db.query(
        'tb_books',
        where: 'title = ?',
        whereArgs: ['Dune'],
      );
      expect(rows.first['reading_percentage'], closeTo(0.88, 1e-6));
    } finally {
      sub?.close();
      await destroyDevice(android);
      await destroyDevice(webSim);
    }
  });

  test(
      '3. 250-book bandwidth benchmark: single progress sync <= 2 requests & < 2 KB',
      () async {
    final android = await createDevice('Pixel-250', 'android');
    final windows = await createDevice('Win-250', 'windows');
    try {
      final now = DateTime.now().toUtc().toIso8601String();
      await android.db.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < 250; i++) {
          final fakeMd5 = md5.convert(utf8.encode('bench-book-$i')).toString();
          batch.insert('tb_books', {
            'title': 'Benchmark Book #$i',
            'cover_path': '',
            'file_path': 'file/bench_$i.epub',
            'last_read_position': 'epubcfi(/6/2!/4/2/1:0)',
            'reading_percentage': 0.10,
            'author': 'Author $i',
            'is_deleted': 0,
            'description': 'Book $i',
            'rating': 4.0,
            'group_id': 0,
            'file_md5': fakeMd5,
            'create_time': now,
            'update_time': now,
          });
        }
        await batch.commit(noResult: true);
      });

      // Baseline full sync for both clients (settle initial default themes/groups).
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await windows.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );

      final winBefore = await windows.db.query('tb_books');
      expect(winBefore.length, greaterThanOrEqualTo(250));

      // Now reset traffic counters and update ONLY 1 book's reading progress.
      android.client.resetTrafficMetrics();
      windows.client.resetTrafficMetrics();

      final turnedAt = DateTime.now().toUtc().toIso8601String();
      await android.db.update(
        'tb_books',
        {
          'last_read_position': 'epubcfi(/6/42!/4/6/1:12)',
          'reading_percentage': 0.64,
          'update_time': turnedAt,
        },
        where: 'title = ?',
        whereArgs: ['Benchmark Book #123'],
      );

      final pushRes =
          await android.sync(syncBookBlobs: false, syncCovers: false);
      expect(pushRes.success, isTrue);
      expect(pushRes.remotePushed, isTrue);
      // ignore: avoid_print
      print(
        '[250-book benchmark] push: ${android.client.requestCount} reqs, '
        'sent=${android.client.bytesSent}B, recv=${android.client.bytesReceived}B, '
        'total=${android.client.totalBytes}B',
      );
      expect(
        android.client.requestCount,
        lessThanOrEqualTo(2),
        reason: 'Expected <= 2 HTTP requests for single-book delta push',
      );
      expect(
        android.client.totalBytes,
        lessThan(2048),
        reason:
            'Expected < 2 KB total wire payload, got ${android.client.totalBytes} B',
      );

      final pullRes =
          await windows.sync(syncBookBlobs: false, syncCovers: false);
      expect(pullRes.success, isTrue);
      expect(pullRes.localDbChanged, isTrue);
      // ignore: avoid_print
      print(
        '[250-book benchmark] pull: ${windows.client.requestCount} reqs, '
        'sent=${windows.client.bytesSent}B, recv=${windows.client.bytesReceived}B, '
        'total=${windows.client.totalBytes}B',
      );
      expect(windows.client.requestCount, 1);
      expect(
        windows.client.totalBytes,
        lessThan(1500),
        reason:
            'Expected < 1.5 KB pull payload, got ${windows.client.totalBytes} B',
      );

      final updated = await windows.db.query(
        'tb_books',
        where: 'title = ?',
        whereArgs: ['Benchmark Book #123'],
      );
      expect(updated.first['reading_percentage'], closeTo(0.64, 1e-6));
      expect(updated.first['last_read_position'], 'epubcfi(/6/42!/4/6/1:12)');
      // This write did not include last_read_at. Both copies must still
      // reflect the time supplied by the cloud in the original receipt.
      expect(updated.single['last_read_at'], turnedAt);
      final origin = await android.db.query(
        'tb_books',
        where: 'title = ?',
        whereArgs: ['Benchmark Book #123'],
      );
      expect(origin.single['last_read_at'], turnedAt);
      expect(origin.single['last_read_position'],
          updated.single['last_read_position']);
      expect(pushRes.lastSeq, pullRes.lastSeq);
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
    }
  });

  test('4. Offline thought conflict preserved & resolved across 3 ends',
      () async {
    final android = await createDevice('Pixel-Note', 'android');
    final windows = await createDevice('Win-Note', 'windows');
    final webSim = await createDevice('Web-Note', 'web');
    try {
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      final andDune = (await android.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      final now = DateTime.now().toUtc().toIso8601String();
      final noteIdA = await android.db.insert('tb_notes', {
        'book_id': andDune['id'],
        'content': 'Fear is the mind-killer.',
        'cfi': 'epubcfi(/6/8!/4/10/1:0)',
        'chapter': 'Chapter 1',
        'type': 'thought:t1',
        'color': '66CCFF',
        'reader_note': 'Initial thought',
        'create_time': now,
        'update_time': now,
      });

      // Sync initial thought to both clients.
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await windows.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      final winNotes = await windows.db.query(
        'tb_notes',
        where: 'cfi = ?',
        whereArgs: ['epubcfi(/6/8!/4/10/1:0)'],
      );
      expect(winNotes.length, 1);
      final noteIdB = winNotes.first['id'] as int;

      // Offline concurrent edits on Android and Windows.
      await android.db.update(
        'tb_notes',
        {
          'reader_note': 'Android offline draft',
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [noteIdA],
      );
      await windows.db.update(
        'tb_notes',
        {
          'reader_note': 'Windows offline draft',
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [noteIdB],
      );

      // Both sync → server & both clients must preserve BOTH heads as a conflict.
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      await android.sync(syncBookBlobs: false, syncCovers: false);

      final conflictsA = await android.db.query(ThoughtConflicts.table);
      final conflictsB = await windows.db.query(ThoughtConflicts.table);
      expect(conflictsA.length, 1);
      expect(conflictsB.length, 1);
      final tvA = ThoughtVersions.fromJson(
        jsonDecode(conflictsA.first['versions'] as String) as Map,
      );
      expect(tvA.pending, isTrue);
      expect(
        tvA.heads.values.toSet(),
        containsAll({'Android offline draft', 'Windows offline draft'}),
      );

      // Web lists notes, sees conflict, and resolves it via /api/notes/<key>/resolve-conflict.
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: andDune['file_md5'] as String?,
        filePath: andDune['file_path'] as String,
        title: 'Dune',
      );
      final noteKey = SyncKeyBuilder.noteKey(
        bookKey: bookKey,
        type: 'thought:t1',
        cfi: 'epubcfi(/6/8!/4/10/1:0)',
        createTimeIso: now,
        content: 'Fear is the mind-killer.',
      );
      final resolveRes = await http.post(
        Uri.parse(
          '$serverUrl/api/notes/${Uri.encodeComponent(noteKey)}/resolve-conflict',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'X-Anx-Library': webSim.client.libraryId,
          'X-Anx-Generation': webSim.client.generation,
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'readerNote': 'Merged final thought'}),
      );
      expect(resolveRes.statusCode, 200);

      // Both native clients pull the resolution and clear their conflict table.
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      expect(await android.db.query(ThoughtConflicts.table), isEmpty);
      expect(await windows.db.query(ThoughtConflicts.table), isEmpty);
      final finalA = await android.db
          .query('tb_notes', where: 'id = ?', whereArgs: [noteIdA]);
      final finalB = await windows.db
          .query('tb_notes', where: 'id = ?', whereArgs: [noteIdB]);
      expect(finalA.first['reader_note'], 'Merged final thought');
      expect(finalB.first['reader_note'], 'Merged final thought');
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
      await destroyDevice(webSim);
    }
  });

  test('5. Reading time G-Counter accumulation & checkpoint crash recovery',
      () async {
    final android = await createDevice('Pixel-RT', 'android');
    final windows = await createDevice('Win-RT', 'windows');
    final webSim = await createDevice('Web-RT', 'web');
    try {
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      final duneA = (await android.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      final duneB = (await windows.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      const day = '2026-12-25';

      await android.db.insert('tb_reading_time', {
        'book_id': duneA['id'],
        'date': day,
        'reading_time': 120,
      });
      await windows.db.insert('tb_reading_time', {
        'book_id': duneB['id'],
        'date': day,
        'reading_time': 180,
      });

      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: duneA['file_md5'] as String?,
        filePath: duneA['file_path'] as String,
        title: 'Dune',
      );
      final webRt = await http.post(
        Uri.parse(
          '$serverUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'X-Anx-Library': webSim.client.libraryId,
          'X-Anx-Generation': webSim.client.generation,
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'date': day,
          'deltaSeconds': 60,
          'idempotencyKey': 'web-rt-test-1',
        }),
      );
      expect(webRt.statusCode, 200);

      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      await android.sync(syncBookBlobs: false, syncCovers: false);

      Future<int> readDayTotal(Database db, int bookId) async {
        final rows = await db.query(
          'tb_reading_time',
          where: 'book_id = ? AND date = ?',
          whereArgs: [bookId, day],
        );
        return rows.fold<int>(
          0,
          (sum, r) => sum + ((r['reading_time'] as num?)?.toInt() ?? 0),
        );
      }

      expect(await readDayTotal(android.db, duneA['id'] as int), 360);
      expect(await readDayTotal(windows.db, duneB['id'] as int), 360);

      // Simulate crash leaving a pending ReadingTimeCheckpoint while sync_meta
      // still lags behind, plus 45s of new reading on Android.
      final counters = await android.metaStore.loadAllReadingTimeCounters();
      final applied = await android.metaStore.loadAppliedReadingTotals();
      final restoreGen = await android.metaStore.restoreGeneration;
      await android.db.transaction((txn) async {
        await ReadingTimeCheckpoint.record(
          txn,
          SyncV2MergeOutcome(
            books: const {},
            notes: const {},
            groups: const {},
            tags: const {},
            bookTags: const {},
            themes: const {},
            readingTimeByDevice: counters,
            mergedReadingTotals: applied,
            progressNotices: const [],
            localDbChanged: true,
            booksUpdatedCount: 0,
            notesUpdatedCount: 0,
            readingTimeCellsUpdated: 1,
          ),
          await android.metaStore.getOrCreateDeviceId(),
          restoreGen,
          const [],
        );
      });
      // Corrupt appliedTotals downward to prove recover() restores them before diffing.
      await android.metaStore.saveReadingTimeState(
        countersByDevice: counters,
        appliedTotals: {SyncKeyBuilder.readingTimeKey(bookKey, day): 120},
      );
      // Now add 45 real seconds locally.
      await android.db.insert('tb_reading_time', {
        'book_id': duneA['id'],
        'date': day,
        'reading_time': 45,
      });

      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      expect(await readDayTotal(android.db, duneA['id'] as int), 405);
      expect(await readDayTotal(windows.db, duneB['id'] as int), 405);
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
      await destroyDevice(webSim);
    }
  });

  test(
      '6. SHA-256 blob dedup upload (0-byte match) & on-demand verified download',
      () async {
    final uploader = await createDevice('Uploader', 'android');
    final downloader = await createDevice('Downloader', 'windows');
    final deduper = await createDevice('Deduper', 'android');
    try {
      final payload = List<int>.generate(4096, (i) => (i * 37 + 13) & 0xFF);
      final expectedSha = sha256.convert(payload).toString();
      final expectedMd5 = md5.convert(payload).toString();

      await File(p.join(uploader.rootDir.path, 'file', 'dedup.epub'))
          .writeAsBytes(payload);
      final now = DateTime.now().toUtc().toIso8601String();
      await uploader.db.insert('tb_books', {
        'title': 'Dedup Novel',
        'cover_path': '',
        'file_path': 'file/dedup.epub',
        'last_read_position': '',
        'reading_percentage': 0.0,
        'author': 'Author',
        'is_deleted': 0,
        'description': '',
        'rating': 0.0,
        'group_id': 0,
        'file_md5': expectedMd5,
        'create_time': now,
        'update_time': now,
      });

      final upRes = await uploader.sync(syncCovers: false);
      expect(upRes.success, isTrue);
      expect(upRes.booksUploaded, 1);

      // Downloader syncs metadata; downloads on-demand by SHA-256 & verifies bytes.
      final dlMetaRes =
          await downloader.sync(syncBookBlobs: false, syncCovers: false);
      expect(dlMetaRes.success, isTrue);
      final blobs =
          await CloudSyncEngine.loadCachedBookBlobs(downloader.metaStore);
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: expectedMd5,
        filePath: 'file/dedup.epub',
        title: 'Dedup Novel',
      );
      expect(blobs[bookKey]?.fileSha256, expectedSha);
      expect(
          await uploader.metaStore
              .wasBookShared(expectedMd5, 'file/dedup.epub'),
          isTrue);
      expect(
          await downloader.metaStore
              .wasBookShared(expectedMd5, 'file/dedup.epub'),
          isTrue);
      expect(
          await downloader.client.verifyBookCopy(bookKey, expectedSha), isTrue);
      expect(await downloader.client.verifyBookCopy('md5:other', expectedSha),
          isFalse);
      expect(
          await downloader.client.verifyBookCopy(bookKey, 'a' * 64), isFalse);

      final remoteFile = Directory(p.join(serverTempDir.path, 'data', 'blobs'))
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => p.basename(file.path).startsWith(expectedSha));
      final original = await remoteFile.readAsBytes();
      try {
        await remoteFile.writeAsBytes([...original]..[0] = original[0] ^ 1,
            flush: true);
        expect(await downloader.client.verifyBookCopy(bookKey, expectedSha),
            isFalse,
            reason:
                'Matching metadata and file size cannot prove a usable remote copy');
      } finally {
        await remoteFile.writeAsBytes(original, flush: true);
      }

      final destPath = p.join(downloader.rootDir.path, 'file', 'dedup.epub');
      expect(File(destPath).existsSync(), isFalse);
      await downloader.client.downloadBlob(
        sha256Hex: expectedSha,
        destPath: destPath,
      );
      expect(await File(destPath).readAsBytes(), payload);

      // Third client imports a different book row with identical bytes -> 0-byte dedup!
      await File(p.join(deduper.rootDir.path, 'file', 'copy_of_dedup.epub'))
          .writeAsBytes(payload);
      await deduper.db.insert('tb_books', {
        'title': 'Dedup Novel Copy',
        'cover_path': '',
        'file_path': 'file/copy_of_dedup.epub',
        'last_read_position': '',
        'reading_percentage': 0.0,
        'author': 'Author',
        'is_deleted': 0,
        'description': '',
        'rating': 0.0,
        'group_id': 0,
        'file_md5': '',
        'create_time': now,
        'update_time': now,
      });
      // First sync pulls existing blobs, then uploads/dedups our new local book.
      final dedupRes = await deduper.sync(syncCovers: false);
      expect(dedupRes.success, isTrue);
      expect(dedupRes.booksDeduplicated, 1);
      expect(dedupRes.booksUploaded, 0);
    } finally {
      await destroyDevice(uploader);
      await destroyDevice(downloader);
      await destroyDevice(deduper);
    }
  });

  test('7. Revoking device token immediately returns 401 and halts sync & SSE',
      () async {
    final admin = await createDevice('Admin-Dev', 'windows');
    final victim = await createDevice('Revoked-Dev', 'android');
    CloudSseSubscription? victimSub;
    try {
      expect(
        (await victim.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );

      // Admin lists devices and revokes victim.
      final devices = await admin.client.listDevices();
      expect(devices.any((d) => d.deviceId == victim.client.deviceId), isTrue);
      await admin.client.revokeDevice(victim.client.deviceId);

      // Victim's next sync immediately fails with SyncFailure.access (401).
      final failRes =
          await victim.sync(syncBookBlobs: false, syncCovers: false);
      expect(failRes.success, isFalse);
      expect(failRes.failure, SyncFailure.access);

      // Victim's SSE subscription triggers onAuthRevoked immediately.
      final revokedCompleter = Completer<void>();
      victimSub = victim.client.subscribeEvents(
        since: 0,
        onEvent: (_) {},
        onAuthRevoked: () {
          if (!revokedCompleter.isCompleted) revokedCompleter.complete();
        },
      );
      await revokedCompleter.future.timeout(const Duration(seconds: 5));
    } finally {
      victimSub?.close();
      await destroyDevice(admin);
      await destroyDevice(victim);
    }
  });
  test('fresh queue cannot send an existing database to another server',
      () async {
    final device = await createDevice('Phone-isolation', 'android');
    addTearDown(() => destroyDevice(device));
    final first = await device.sync();
    expect(first.success, isTrue, reason: first.errorMessage);
    expect(first.remotePushed, isFalse);
    // A has a local offline change that would be uploaded by an empty queue.
    final bookBytes = utf8.encode('private offline copy');
    final file = File(p.join(device.rootDir.path, 'file', 'offline.epub'));
    await file.writeAsBytes(bookBytes);
    final now = DateTime.now().toUtc().toIso8601String();
    final bookId = await device.db.insert('tb_books', {
      'title': 'Offline book',
      'author': 'test',
      'description': 'own copy',
      'cover_path': '',
      'file_path': 'file/offline.epub',
      'file_md5': md5.convert(bookBytes).toString(),
      'last_read_position': 'epubcfi(/6/6!/4/2/1:0)',
      'reading_percentage': 0.35,
      'is_deleted': 0,
      'rating': 0.0,
      'group_id': 0,
      'create_time': now,
      'update_time': now,
    });
    await device.db.insert('tb_notes', {
      'book_id': bookId,
      'content': 'paragraph',
      'reader_note': 'local draft A',
      'chapter': 'One',
      'type': 'thought:t1',
      'color': '66CCFF',
      'cfi': 'epubcfi(/6/6!/4/2/1:0)',
      'create_time': now,
      'update_time': now,
    });
    // A real, valid login to B must not let a new queue reuse A's book database.
    final (otherProcess, otherUrl) = await startServer('second-library');
    addTearDown(() => stopCloudTestServer(otherProcess));
    final b = await CloudSyncClient.loginDevice(
        url: otherUrl,
        password: masterPassword,
        deviceId: device.client.deviceId,
        deviceName: 'Phone-isolation',
        platform: 'android');
    expect(b.libraryId, isNot(device.client.libraryId));
    final second = CloudSyncClient(
        baseUrl: otherUrl,
        deviceId: b.deviceId,
        token: b.token,
        libraryId: b.libraryId,
        generation: b.generation);
    addTearDown(second.close);
    final other =
        SyncMetaStore(dbPathOverride: p.join(device.rootDir.path, 'other.db'));
    addTearDown(other.close);
    final blocked = await CloudSyncEngine(metaStore: other)
        .runSync(client: second, localDb: device.db);
    expect(blocked.success, isFalse);
    expect(second.requestCount, 0);
    expect(await second.listBooks(includeDeleted: true), isEmpty);
    expect(await other.getKv('cloud_binding'), isNull);
    expect(await file.readAsBytes(), bookBytes);
    expect(
        (await device.db.query('tb_books', where: 'id=?', whereArgs: [bookId]))
            .single['reading_percentage'],
        0.35);
    expect(
        (await device.db
                .query('tb_notes', where: 'book_id=?', whereArgs: [bookId]))
            .single['reader_note'],
        'local draft A');
    // It must still be possible to send those changes to A.
    final returned = await device.sync();
    expect(returned.success, isTrue, reason: returned.errorMessage);
    expect(returned.booksUploaded, 1);
    expect(await second.listBooks(includeDeleted: true), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
      'browser TXT to two native libraries: verify source identity and fetch only on demand',
      () async {
    final phone = await createDevice('Phone-txt', 'android');
    addTearDown(() => destroyDevice(phone));
    final desktop = await createDevice('Desktop-txt', 'windows');
    addTearDown(() => destroyDevice(desktop));
    final input = utf8.encode('第十二章 归来\n这里是浏览器上传的正文\nChapter 13 Next\nReader');
    final digest = md5.convert(input).toString();
    final upload = await http.post(Uri.parse('$serverUrl/api/books/import'),
        headers: {
          'Authorization': 'Bearer ${phone.client.token}',
          'X-Anx-Library': phone.client.libraryId,
          'X-Anx-Generation': phone.client.generation,
          'X-Filename': Uri.encodeComponent('CON:同名.txt'),
          'Content-Type': 'text/plain',
        },
        body: input);
    expect(upload.statusCode, 201, reason: upload.body);
    for (final device in [phone, desktop]) {
      final result = await device.sync(syncCovers: false, syncBookBlobs: false);
      expect(result.success, isTrue, reason: result.errorMessage);
      final row = (await device.db
              .query('tb_books', where: 'file_md5=?', whereArgs: [digest]))
          .single;
      final path = syncFilePath(row['file_path'] as String, 'file');
      expect(path, endsWith('.epub'));
      final dest = File(p.join(device.rootDir.path, path));
      expect(await dest.exists(), false);
      final key = 'md5:$digest';
      final info =
          (await CloudSyncEngine.loadCachedBookBlobs(device.metaStore))[key]!;
      await device.client.downloadBookFile(
          bookKey: key, destPath: dest.path, expectedSha256: info.fileSha256);
      final book = Book.mock()
        ..filePath = path
        ..md5 = digest;
      expect(await matchesLibraryEdition(book, dest), true);
      final original = await http.get(
          Uri.parse(
              '$serverUrl/api/books/${Uri.encodeComponent(key)}/original'),
          headers: {
            'Authorization': 'Bearer ${device.client.token}',
            'X-Anx-Library': device.client.libraryId,
            'X-Anx-Generation': device.client.generation,
          });
      expect(original.bodyBytes, input);
    }
  });
  test(
      'explicit copy leaves 80 local books untouched and takes cloud from 120 to 122',
      () async {
    final (process, url) = await startServer('copyOnly');
    addTearDown(() => stopCloudTestServer(process));
    final root = await Directory.systemTemp.createTemp('anx-copy');
    addTearDown(() => root.delete(recursive: true));
    final db = await _openLocalLibraryDb(p.join(root.path, 'source.db'));
    addTearDown(db.close);
    LibraryWorkspace.simulateRestart();
    await Directory(p.join(root.path, 'file')).create();
    await Directory(p.join(root.path, 'cover')).create();
    final now = DateTime.now().toUtc().toIso8601String();
    final keys = <String>[];
    for (var i = 0; i < 80; i++) {
      final data = utf8.encode('local-copy-$i');
      final digest = md5.convert(data).toString();
      keys.add('md5:$digest');
      final path = 'file/$i.${i == 1 ? 'cbz' : 'epub'}';
      if (i != 5) await File(p.join(root.path, path)).writeAsBytes(data);
      if (i == 0) {
        await File(p.join(root.path, 'cover', 'local.png'))
            .writeAsString('cover');
      }
      final id = await db.insert('tb_books', {
        'title': 'edition $i',
        'author': 'Book $i',
        'file_path': path,
        'cover_path': i == 0 ? 'cover/local.png' : '',
        'file_md5': i == 0 ? null : digest,
        'is_deleted': i == 6 ? 1 : 0,
        'reading_percentage': 0.57,
        'last_read_position': 'p$i',
        'group_id': 0,
        'create_time': now,
        'update_time': now
      });
      if (i < 3) {
        await db.insert('tb_notes', {
          'book_id': id,
          'content': 'excerpt $i',
          'cfi': 'pos$i',
          'chapter': 'Chapter 1',
          'type': 'thought:t$i',
          'color': '66CCFF',
          'reader_note': 'my note $i',
          'create_time': now,
          'update_time': now
        });
        await db.insert('tb_reading_time',
            {'book_id': id, 'date': '2026-01-01', 'reading_time': 120 + i});
      }
    }
    final before = await db.query('tb_books');
    Future<Map<String, dynamic>> catalog() async => {
          ...await CloudSyncClient.previewLibrary(
              url: url,
              password: masterPassword,
              copyCatalog: true,
              useCertificateTrust: false),
          'url': url
        };
    final empty = await catalog();
    final login = await CloudSyncClient.loginDevice(
        url: url,
        password: masterPassword,
        preview: empty,
        deviceName: 'One-time copy',
        platform: 'android',
        useCertificateTrust: false);
    final client = CloudSyncClient(
        baseUrl: url,
        token: login.token,
        deviceId: login.deviceId,
        libraryId: login.libraryId,
        generation: login.generation,
        useCertificateTrust: false);
    addTearDown(client.close);
    final seed = <SyncBookRecord>[];
    for (var i = 0; i <= 120; i++) {
      final data = utf8.encode(
          i == 3 || i == 120 ? 'local-copy-${i == 3 ? 3 : 4}' : 'seed $i');
      final md = md5.convert(data).toString();
      final json = {
        'bookKey': 'md5:$md',
        'fileMd5': md,
        'title': 'edition $i',
        'filePath': 'file/$md.epub',
        'coverPath': '',
        'groupKey': 'group:root',
        'readingPercentage': 0.9,
        'createTimeIso': now,
        'progressUpdateTimeIso': now,
        'isDeleted': i == 120
      };
      seed.add(SyncBookRecord.fromJson(json));
    }
    await client
        .push(CloudPushRequest(idempotencyKey: 'seed-copy-test', books: seed));
    final remote = await catalog();
    expect(remote['bookCount'], 120);
    final plan = await LibraryCopy.preview(db, root.path, remote);
    CopyStatus status(int i) =>
        plan.items.singleWhere((e) => e.book.bookKey == keys[i]).status;
    expect(status(0), CopyStatus.sameTitle);
    expect(status(3), CopyStatus.duplicate);
    expect(status(4), CopyStatus.deleted);
    expect(status(5), CopyStatus.unavailable);
    expect(plan.items.any((e) => e.book.bookKey == keys[6]), false);
    expect((await catalog())['bookCount'], 120);
    final selected = keys.take(2).toSet();
    await expectLater(plan.copy(client, {keys[4]}), throwsStateError);
    final other = CloudSyncClient(
        baseUrl: url,
        token: login.token,
        deviceId: login.deviceId,
        libraryId: login.libraryId,
        generation: 'other',
        useCertificateTrust: false);
    addTearDown(other.close);
    await expectLater(plan.copy(other, selected), throwsStateError);
    expect(other.requestCount, 0);
    final original = File(p.join(root.path, 'file', '0.epub'));
    final savedBytes = await original.readAsBytes();
    await original.writeAsString('changed after preview');
    expect((await plan.copy(client, {keys.first})).failed, hasLength(1));
    expect((await catalog())['bookCount'], 120);
    await original.writeAsBytes(savedBytes);
    final result = await plan.copy(client, selected);
    expect(result.failed, isEmpty);
    expect(result.copied, hasLength(2));
    expect((await catalog())['bookCount'], 122);
    final retry = await plan.copy(client, selected);
    expect(retry.skipped, hasLength(2));
    expect((await catalog())['bookCount'], 122);
    final target = await _openLocalLibraryDb(p.join(root.path, 'target.db'));
    addTearDown(target.close);
    final meta =
        SyncMetaStore(dbPathOverride: p.join(root.path, 'remote_meta.db'));
    addTearDown(meta.close);
    final sync = await CloudSyncEngine(metaStore: meta).runSync(
        client: client,
        localDb: target,
        options: CloudSyncOptions(
            syncBookBlobs: false, baseDirPath: p.join(root.path, 'remote')));
    expect(sync.success, true, reason: sync.errorMessage);
    await expectLater(
        LibraryCopy.preview(target, p.join(root.path, 'remote'), remote),
        throwsStateError);
    final notes = await target.query('tb_notes');
    expect(notes.map((n) => n['reader_note']),
        unorderedEquals(['my note 0', 'my note 1']));
    expect(
        (await target.query('tb_reading_time')).map((e) => e['reading_time']),
        unorderedEquals([120, 121]));
    final cloud = (await client.listBooks())
        .singleWhere((e) => e.record.bookKey == keys.first);
    expect(cloud.record.readingPercentage, 0.57);
    expect(
        await File(p.join(root.path, 'remote', cloud.record.coverPath))
            .readAsString(),
        'cover');
    expect(await db.query('tb_books'), before);
    await db.update('tb_books', {'reading_percentage': 0.95}, where: 'id=1');
    expect(
        (await client.listBooks())
            .singleWhere((e) => e.record.bookKey == keys.first)
            .record
            .readingPercentage,
        0.57);
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('permanent removal wins over offline restore until a verified reimport',
      () async {
    final dev = await createDevice('offline-expiry', 'windows');
    addTearDown(() => destroyDevice(dev));
    final body = utf8.encode('offline expired original');
    final hash = md5.convert(body).toString();
    final key = 'md5:$hash';
    final file = File(p.join(dev.rootDir.path, 'file', 'expired.epub'));
    await file.writeAsBytes(body);
    await dev.db.insert(
        'tb_books',
        Book.mock()
            .copyWith(
                title: '永久删除',
                filePath: 'file/expired.epub',
                coverPath: '',
                md5: hash)
            .toMap());
    Future<Book> local() async => Book.fromDb((await dev.db.query('tb_books',
        where: 'file_md5=?', whereArgs: [hash])).single);
    final bin = RecentlyDeleted(dev.db, root: dev.rootDir.path);
    Future<void> cycle() async {
      final result = await dev.sync();
      expect(result.success, true, reason: result.errorMessage);
      await bin.reconcile(cloudReconciled: true);
    }

    await cycle();
    final headers = {
      'authorization': 'Bearer ${dev.client.token}',
      'x-anx-library': dev.client.libraryId,
      'x-anx-generation': dev.client.generation
    };
    final url = Uri.parse('$serverUrl/api/books/${Uri.encodeComponent(key)}');
    final removed = await http.delete(url, headers: headers);
    expect(removed.statusCode, 200);
    await cycle();
    final entry = (await bin.entries()).singleWhere((e) => e.book.md5 == hash);
    final expired = await http.post(Uri.parse('$serverUrl/api/books/trash'),
        headers: headers,
        body: jsonEncode({
          'action': 'expire',
          'books': {key: jsonDecode(removed.body)['deleteHlc']}
        }));
    expect(jsonDecode(expired.body)['skipped'], 0);
    // The local client has not observed the new deletion decision yet.
    await bin.restore(entry);
    expect((await local()).isDeleted, false);
    await cycle();
    expect((await local()).isDeleted, true);
    expect((await bin.entries()).where((e) => e.book.md5 == hash), isEmpty);
    expect((await dev.client.lookupBook(key))!.record.permanentlyDeleted, true);

    // BookDao.save reactivates the existing row on reimport. A wrong local
    // file cannot authorize this transition, even with the current version.
    Future<void> reimport(List<int> bytes) async {
      await file.writeAsBytes(bytes);
      await dev.db.update('tb_books', {'is_deleted': 0, 'deleted_at_ms': null},
          where: 'file_md5=?', whereArgs: [hash]);
      await cycle();
    }

    await reimport(utf8.encode('different edition'));
    expect((await local()).isDeleted, true);
    await reimport(body);
    expect((await local()).isDeleted, false);
    expect((await dev.client.lookupBook(key))!.record.isDeleted, false);
  });

  test(
      'two cached clients: offline note, web trash, native restore and exact expiry',
      () async {
    final a = await createDevice('offline-1', 'android');
    final b = await createDevice('offline-2', 'windows');
    addTearDown(() async {
      await destroyDevice(a);
      await destroyDevice(b);
    });
    final body = utf8.encode('my offline edition');
    final hash = md5.convert(body).toString();
    final now = DateTime.now();
    Future<Book> row(_TestDevice d) async => Book.fromDb(
        (await d.db.query('tb_books', where: 'file_md5=?', whereArgs: [hash]))
            .single);
    File file(_TestDevice d) =>
        File(p.join(d.rootDir.path, 'file', 'offline-1.epub'));
    await a.db.insert(
        'tb_books',
        Book.mock()
            .copyWith(
                id: 1,
                title: '双端',
                filePath: 'file/offline-1.epub',
                coverPath: '',
                md5: hash,
                readingPercentage: .32)
            .toMap());
    await file(a).writeAsBytes(body);
    expect((await a.sync()).success, true);
    expect((await b.sync()).success, true);
    final original = await row(b);
    await b.client
        .downloadBookFile(bookKey: 'md5:$hash', destPath: file(b).path);
    final ah = {
      'authorization': 'Bearer ${a.client.token}',
      'x-anx-library': a.client.libraryId,
      'x-anx-generation': a.client.generation
    };
    final url =
        Uri.parse('$serverUrl/api/books/${Uri.encodeComponent('md5:$hash')}');
    final removed = await http.delete(url, headers: ah);
    expect(removed.statusCode, 200);
    final stamp = jsonDecode(removed.body)['deletedAtMs'] as int;
    final binA = RecentlyDeleted(a.db, root: a.rootDir.path);
    var clock = DateTime.now();
    final binB = RecentlyDeleted(b.db, root: b.rootDir.path, now: () => clock);
    Future<void> cycle(_TestDevice d, RecentlyDeleted bin) async {
      final r = await d.sync();
      expect(r.success, true, reason: r.errorMessage);
      await bin.reconcile(cloudReconciled: true);
    }

    await cycle(a, binA);
    expect(file(a).existsSync(), false);
    expect(file(b).existsSync(), true);
    await b.db.insert('tb_notes', {
      'book_id': original.id,
      'content': 'offline',
      'cfi': 'epubcfi(/6/2!/4/2)',
      'type': 'thought:t-offline',
      'reader_note': '离线补记',
      'color': '66CCFF',
      'chapter': 'Chapter 1',
      'create_time': now.toIso8601String(),
      'update_time': now.toIso8601String()
    });
    await cycle(b, binB);
    expect((await row(b)).isDeleted, true);
    expect(file(b).existsSync(), false);
    final entry = (await binB.entries()).singleWhere((e) => e.book.md5 == hash);
    expect(entry.hasOriginal, true);
    expect(entry.book.deletedAtMs, stamp);
    await cycle(a, binA);
    final aEntry =
        (await binA.entries()).singleWhere((e) => e.book.md5 == hash);
    await binA.restore(aEntry);
    await cycle(a, binA);
    // Peer was away past the first deletion's expiry, but A already restored it.
    clock = DateTime.fromMillisecondsSinceEpoch(stamp)
        .add(const Duration(days: 31));
    await binB.reconcile(); // opening the shelf before the first cloud pull
    await cycle(b, binB);
    for (final d in [a, b]) {
      final book = await row(d);
      expect(book.isDeleted, false);
      expect(book.readingPercentage, closeTo(.32, .0001));
      expect(await file(d).readAsBytes(), body);
      expect(
          (await d.db
                  .query('tb_notes', where: 'book_id=?', whereArgs: [book.id]))
              .single['reader_note'],
          '离线补记');
    }
    expect((await row(b)).id, original.id);
    await binB.move(await row(b));
    await cycle(b, binB);
    clock = clock.add(const Duration(days: 30));
    await cycle(b, binB);
    expect((await binB.entries()).where((e) => e.book.md5 == hash), isEmpty);
    expect(Directory(p.join(b.rootDir.path, '.trash', 'library')).listSync(),
        isEmpty);
  });

  test(
      'release is bound to the exact book, re-download and never upload during cleanup',
      () async {
    final dev = await createDevice('cleanup', 'android');
    addTearDown(() async {
      SyncClientFactory.resetCurrentClient();
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      await destroyDevice(dev);
    });
    final bytes = utf8.encode('only edition goes here');
    final other = utf8.encode('wrong edition is here!');
    final hash = md5.convert(bytes).toString();
    final path = File(p.join(dev.rootDir.path, 'file', 'only.epub'));
    await path.writeAsBytes(bytes);
    final id = await dev.db.insert(
        'tb_books',
        Book.mock()
            .copyWith(title: 'only', filePath: 'file/only.epub', md5: hash)
            .toMap());
    Future<Book> current() async => Book.fromDb(
        (await dev.db.query('tb_books', where: 'id=?', whereArgs: [id]))
            .single);
    expect((await dev.sync(syncBookBlobs: false)).success, true);
    final book = await current();
    await LibraryWorkspace.scheduleCloud(dev.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    SyncClientFactory.setClientForTesting(dev.client);
    final files = CloudBookFiles(
        SyncFileSession(dev.client), dev.db, dev.metaStore, dev.rootDir.path);
    expect(await files.release(book), 0);
    expect((await dev.client.lookupBook('md5:$hash'))!.blob.hasFile, false);
    expect(
        await files.release(book, confirmUpload: (size, url) async {
          expect(size, bytes.length);
          expect(url, serverUrl);
          return false;
        }),
        0);
    expect(path.existsSync(), true);
    await path.writeAsBytes(other);
    await expectLater(files.release(book, confirmUpload: (_, __) async => true),
        throwsFormatException);
    expect((await dev.client.lookupBook('md5:$hash'))!.blob.hasFile, false);
    expect((await dev.sync()).failedFiles, contains('only.epub'));
    await path.writeAsBytes(bytes);
    expect(await files.release(book, confirmUpload: (_, __) async => true),
        bytes.length);
    expect(path.existsSync(), false);
    await files.download(book);
    expect(await path.readAsBytes(), bytes);
    await dev.db.update('tb_books', {'file_path': 'file/changed.epub'},
        where: 'id=?', whereArgs: [id]);
    await expectLater(files.release(book), throwsStateError);
    expect(path.existsSync(), true);
    await dev.db.update('tb_books', {'file_path': book.filePath},
        where: 'id=?', whereArgs: [id]);
    expect(await files.release(book), bytes.length);
    await files.download(book);
    final tmp = await dev.db.insert(
        'tb_books',
        Book.mock()
            .copyWith(
                title: 'alias',
                filePath: r'file\ONLY.epub',
                md5: md5.convert(other).toString())
            .toMap());
    await expectLater(files.release(book), throwsA(isA<FileSystemException>()));
    await dev.db.delete('tb_books', where: 'id=?', whereArgs: [tmp]);
    final sha = sha256.convert(bytes).toString();
    final remote = Directory(p.join(serverTempDir.path, 'data', 'blobs'))
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((f) => p.basename(f.path).startsWith(sha));
    await remote.writeAsBytes(other);
    expect(await files.release(book), 0);
    expect(path.existsSync(), true);
    await remote.writeAsBytes(bytes);
    final unpublished = File(p.join(dev.rootDir.path, 'file', 'draft.epub'));
    await unpublished.writeAsBytes(other);
    await dev.db.insert(
        'tb_books',
        Book.mock()
            .copyWith(
                title: 'draft',
                filePath: 'file/draft.epub',
                md5: md5.convert(other).toString())
            .toMap());
    final priorChecks = dev.client.requestCount;
    final stopped = await files.cleanVerified(
        allowComics: true,
        cancelled: () => dev.client.requestCount > priorChecks);
    expect(stopped.cancelled, isTrue);
    expect(stopped.count, 0);
    expect(await path.readAsBytes(), bytes);
    await dev.db.update('anx_cloud_binding', {'scope': 'new-generation'});
    await expectLater(files.cleanVerified(allowComics: true), throwsStateError);
    await expectLater(files.release(book), throwsStateError);
    expect(await path.readAsBytes(), bytes);
    await dev.db.update('anx_cloud_binding', {'scope': LibraryWorkspace.scope});
    final clean = await files.cleanVerified(allowComics: true);
    expect(clean.count, 1);
    expect(clean.kept, 1);
    expect(clean.bytes, bytes.length);
    expect(await unpublished.readAsBytes(), other);
    expect(path.existsSync(), false);
    await files.download(book);
    expect(await path.readAsBytes(), bytes);
    await dev.client.logout();
    await expectLater(
        files.release(book), throwsA(isA<CloudAuthRevokedException>()));
    expect(await path.readAsBytes(), bytes);
  });

  test(
      'a local launch leaves signed-out and older cloud files isolated',
      () async {
    final parent = await Directory.systemTemp.createTemp('older-library');
    SharedPreferences.setMockInitialValues({});
    Future<void> start() async {
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    }

    await start();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await start();
      await parent.delete(recursive: true);
    });
    final identities = <String>[];
    for (final tag in ['old', 'new']) {
      await LibraryWorkspace.scheduleCloud({
        'deviceId': 'phone',
        'token': 'private-$tag',
        'libraryId': 'same',
        'generation': tag,
        'url': 'https://shelf.invalid:443/reader'
      });
      await start();
      final dir = await LibraryWorkspace.directory(parent);
      final db = await _openLocalLibraryDb(
          p.join(dir.path, 'databases', 'app_database.db'));
      await db.insert('tb_books',
          Book.mock().copyWith(title: tag, filePath: 'file/$tag.epub').toMap());
      await db.close();
      await Prefs().prefs.setString('draft', tag);
      final scope = LibraryWorkspace.scope!;
      identities.add(scope);
      if (tag == 'old') await Prefs().clearCloudSyncSession();
    }
    await LibraryWorkspace.scheduleLocal();
    await start();
    expect(LibraryWorkspace.cloud, isFalse);
    expect(Prefs().prefs.getString('draft'), isNull);
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect((await LibraryWorkspace.directory(parent)).path, parent.path);
    final raw = await SharedPreferences.getInstance();
    for (final pair in [('old', identities.first), ('new', identities.last)]) {
      expect(raw.getString('__anxLibrary.${pair.$2}.draft'), pair.$1);
      final dir = Directory(p.join(parent.path, 'anx-cloud', pair.$2));
      final db = await _openLocalLibraryDb(
          p.join(dir.path, 'databases', 'app_database.db'));
      expect((await db.query('tb_books')).single['title'], pair.$1);
      await db.close();
    }
  });
  test(
      'reading assets follow the library, keep local/remote removals and never overwrite a namesake',
      () async {
    final devA = await createDevice('reading-assets-A', 'android');
    final devB = await createDevice('reading-assets-B', 'windows');
    final original = documentPath;
    addTearDown(() async {
      documentPath = original;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      await destroyDevice(devA);
      await destroyDevice(devB);
    });
    Future<void> start(_TestDevice dev) async {
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud(dev.client.config);
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      documentPath = (await LibraryWorkspace.directory(dev.rootDir)).path;
    }

    final conflicts = <String>[];
    Future<void> sync(_TestDevice dev) async {
      final store = SyncMetaStore(
          dbPathOverride: p.join(dev.rootDir.path, 'assets.db'),
          accountScope: LibraryWorkspace.scope);
      try {
        await store.setKv('device_id', dev.client.deviceId);
        await PreferenceSync(store, PreferenceAccess.current()).sync(
            client: dev.client,
            clock: await store.loadClock(),
            device: dev.client.deviceId,
            database: dev.db,
            onAssetConflict: conflicts.add,
            onUploaded: () {},
            onApplied: () {},
            apply: (_, write) => write());
      } finally {
        await store.close();
      }
    }

    await start(devA);
    // HomePage materializes this font even in an empty library. It is also
    // bundled with the web client and should not create a cloud asset.
    const bundledName = 'SourceHanSerifSC-Regular.otf';
    await getFontDir().create(recursive: true);
    await loadDefaultFont();
    final stock = File(p.join(documentPath, 'font', bundledName));
    final bundled = await stock.readAsBytes();
    expect(bundled, await File('assets/fonts/$bundledName').readAsBytes());
    await sync(devA);
    expect(await devA.client.downloadAsset('font', bundledName), isNull);
    const font = '松 墨%20.ttf';
    const day = '本地.jpg', night = '本地_night.jpg';
    final files = {
      'font/$font': 'font A',
      'bgimg/$day': 'day image',
      'bgimg/$night': 'night image'
    };
    for (final e in files.entries) {
      final f = File(p.join(documentPath, e.key));
      await f.create(recursive: true);
      await f.writeAsString(e.value);
    }
    await File(p.join(documentPath, 'font', 'CON.ttf'))
        .writeAsString('invalid');
    await File(p.join(documentPath, 'font', 'private.txt'))
        .writeAsString('invalid');
    await Prefs().prefs.setString(
        'font', jsonEncode({'label': 'a', 'name': 'a', 'path': font}));
    await Prefs().prefs.setString(
        'bgimg',
        jsonEncode({
          'type': 'localFile',
          'path': day,
          'nightPath': night,
          'alignment': 'center'
        }));
    await sync(devA);
    expect((await devA.client.listAssets('font')).map((a) => a.name),
        contains(font));
    expect((await devA.client.listAssets('font')).map((a) => a.name),
        isNot(contains('CON.ttf')));
    await start(devB);
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, false);
    await sync(devB);
    expect(await File(p.join(documentPath, 'font', font)).exists(), isFalse);
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, true);
    await sync(devB);
    for (final e in files.entries) {
      expect(await File(p.join(documentPath, e.key)).readAsString(), e.value);
    }
    expect(jsonDecode(Prefs().prefs.getString('font')!)['path'], font);
    expect(jsonDecode(Prefs().prefs.getString('bgimg')!)['nightPath'], night);
    final localFont = File(p.join(documentPath, 'font', font));
    final dayFile = File(p.join(documentPath, 'bgimg', day));
    await localFont.writeAsString('font B');
    await expectLater(sync(devB), throwsFormatException);
    expect(conflicts, ['font/$font']);
    expect(await localFont.readAsString(), 'font B');
    expect(utf8.decode((await devA.client.downloadAsset('font', font))!),
        'font A');
    await expectLater(
        devB.client.uploadAsset('font', font, await localFont.readAsBytes(),
            createOnly: true),
        throwsA(anything));
    expect(utf8.decode((await devA.client.downloadAsset('font', font))!),
        'font A');
    await localFont.writeAsString('font A');
    await dayFile.delete();
    await devA.client.deleteAsset('font', font);
    await sync(devB);
    await sync(devB);
    expect(await dayFile.exists(), isFalse);
    expect(await devA.client.downloadAsset('font', font), isNull);
    expect(await localFont.readAsString(), 'font A');
    await start(devA);
    // A user replacement can have the same size and name as the stock font.
    bundled.last ^= 1;
    await stock.writeAsBytes(bundled);
    await loadDefaultFont();
    await sync(devA);
    expect(await devA.client.downloadAsset('font', bundledName), bundled);
  });
  test('two devices import different editions with matching paths and covers',
      () async {
    final a = await createDevice('same-A', 'android'),
        b = await createDevice('same-B', 'windows');
    addTearDown(() async {
      SyncClientFactory.resetCurrentClient();
      await destroyDevice(a);
      await destroyDevice(b);
    });
    await LibraryWorkspace.scheduleCloud(a.client.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    final editions = {a: 'same-edition-a', b: 'same-edition-b'};
    for (final e in editions.entries) {
      final dev = e.key, contents = e.value;
      await File(p.join(dev.rootDir.path, 'file', '同名.epub'))
          .writeAsString(contents);
      await File(p.join(dev.rootDir.path, 'cover', '同名.png'))
          .writeAsString('cover-$contents');
      await dev.db.insert(
          'tb_books',
          Book.mock()
              .copyWith(
                  title: '双端同名',
                  filePath: dev == a ? 'file/同名.epub' : r'file\同名.epub',
                  coverPath: dev == a ? 'cover/同名.png' : r'cover\同名.png',
                  md5: md5.convert(utf8.encode(contents)).toString())
              .toMap());
      expect((await dev.sync()).success, true);
    }
    for (final dev in [a, b, a, b]) {
      expect((await dev.sync()).success, true);
      final rows = (await dev.db
              .query('tb_books', where: 'title=?', whereArgs: ['双端同名']))
          .map(Book.fromDb)
          .toList();
      expect(rows, hasLength(2));
      expect(rows.map((b) => b.filePath).toSet(), hasLength(2));
      expect(rows.map((b) => b.coverPath).toSet(), hasLength(2));
      SyncClientFactory.setClientForTesting(dev.client);
      final files = CloudBookFiles(
          SyncFileSession(dev.client), dev.db, dev.metaStore, dev.rootDir.path);
      for (final book in rows) {
        final expected = editions.values.firstWhere(
            (s) => md5.convert(utf8.encode(s)).toString() == book.md5);
        await files.download(book);
        expect(
            await File(p.join(
                    dev.rootDir.path, syncFilePath(book.filePath, 'file')))
                .readAsString(),
            expected);
        expect(
            await File(p.join(
                    dev.rootDir.path, syncFilePath(book.coverPath, 'cover')))
                .readAsString(),
            'cover-$expected');
        if (expected == editions[dev]) {
          expect(syncFilePath(book.filePath, 'file'), 'file/同名.epub');
        }
      }
    }
  });
  test('web edition keeps separate native book IDs, notes, tags and progress',
      () async {
    final phone = await createDevice('Edition-phone', 'android');
    addTearDown(() => destroyDevice(phone));
    final desktop = await createDevice('Edition-desktop', 'windows');
    addTearDown(() => destroyDevice(desktop));
    final browser = await createDevice('Edition-web', 'web');
    addTearDown(() => destroyDevice(browser));
    final headers = {
      'Authorization': 'Bearer ${browser.client.token}',
      'X-Anx-Library': browser.client.libraryId,
      'X-Anx-Generation': browser.client.generation,
    };
    Uri api(String path) => Uri.parse('$serverUrl/api/$path');
    Future<Map> send(String method, String path, Map body) async {
      final req = http.Request(method, api(path))
        ..headers.addAll(headers)
        ..bodyBytes = utf8.encode(jsonEncode(body));
      final res = await http.Response.fromStream(await req.send());
      expect(res.statusCode, inInclusiveRange(200, 201), reason: res.body);
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map;
    }

    Future<Map> upload(String path, String name, {int? version}) async {
      final file = File(p.join(browser.rootDir.path, '$name.epub'));
      writeEpub(file.path, '<p>合成山水 · $name</p>');
      final res = await http.post(api(path),
          headers: {
            ...headers,
            'X-Filename': Uri.encodeComponent('$name.epub'),
            if (version != null) 'X-Anx-Book-Version': version.toString(),
          },
          body: await file.readAsBytes());
      expect(res.statusCode, inInclusiveRange(200, 201), reason: res.body);
      return jsonDecode(utf8.decode(res.bodyBytes)) as Map;
    }

    Future<void> sync(_TestDevice dev) async {
      final result = await dev.sync(syncBookBlobs: false, syncCovers: false);
      expect(result.success, true, reason: result.errorMessage);
    }

    Future<Map> row(_TestDevice dev, Map book) async => (await dev.db.query(
        'tb_books',
        where: 'file_md5=?',
        whereArgs: [book['fileMd5']])).single;

    const cfi = 'epubcfi(/6/2!/4/2/1:2)';
    final old = await upload('books/import', '初版');
    final path = 'books/${Uri.encodeComponent(old['bookKey'])}';
    final tag = await send('POST', 'tags', {'name': '仅留初版'});
    await send('PATCH', path, {
      'addTags': [tag['tagKey']]
    });
    final updated = await send('PATCH', '$path/progress', {
      'lastReadPosition': cfi,
      'readingPercentage': 0.37,
    });
    await send('POST', '$path/notes', {
      'type': 'highlight',
      'content': '合成山水',
      'chapter': '第一章',
      'cfi': cfi,
      'color': '66CCFF',
      'readerNote': '旧版想法',
    });
    await send('POST', '$path/reading-time', {
      'date': '2026-03-15',
      'deltaSeconds': 75,
      'idempotencyKey': 'web-edition-old-time',
    });
    await sync(phone);
    final oldId = (await row(phone, old))['id'];
    final draft = await upload('$path/edition/preview', '增订版',
        version: updated['serverSeq']);
    expect(draft['compatible'], true);
    final copy = await send('POST', '$path/edition', {
      'token': draft['token'],
      'copyProgress': true,
      'copyNotes': true,
    });
    expect(copy['bookKey'], isNot(old['bookKey']));
    for (final dev in [phone, desktop]) {
      await sync(dev);
      final a = await row(dev, old), b = await row(dev, copy);
      expect(a['id'], isNot(b['id']));
      if (dev == phone) expect(a['id'], oldId);
      expect(a['file_path'], isNot(b['file_path']));
      final snapshot = await SqliteSnapshotCodec.extractRawSnapshot(dev.db);
      for (final book in [old, copy]) {
        final key = book['bookKey'];
        final entry = snapshot.books[key]!;
        expect(entry.lastReadPosition, cfi);
        expect(entry.readingPercentage, 0.37);
        final note = snapshot.notes.values.singleWhere((n) => n.bookKey == key);
        expect(note.readerNote, '旧版想法');
        expect(note.cfi, cfi);
        expect(snapshot.bookTags.containsKey(
            SyncKeyBuilder.bookTagKey(key, tag['tagKey'])), book == old);
        expect(snapshot.readingTotals['$key|2026-03-15'], book == old ? 75 : null);
      }
    }
    await phone.db.update(
      'tb_books',
      {
        'last_read_position': 'epubcfi(/6/2!/4/2/1:4)',
        'reading_percentage': 0.62,
        'update_time': DateTime.now().toIso8601String()
      },
      where: 'id=?',
      whereArgs: [(await row(phone, copy))['id']],
    );
    await sync(phone);
    await sync(desktop);
    expect((await row(desktop, old))['reading_percentage'], 0.37);
    expect((await row(desktop, copy))['reading_percentage'], 0.62);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('bookmark fractions round-trip between native EPUB, PDF and web',
      () async {
    final phone = await createDevice('bookmarkPhone', 'android');
    addTearDown(() => destroyDevice(phone));
    final desktop = await createDevice('bookmarkPC', 'windows');
    addTearDown(() => destroyDevice(desktop));
    final now = DateTime.now();
    final directory = p.join(phone.rootDir.path, 'file');
    final epub = p.join(directory, 'bookmark.epub');
    final pdf = p.join(directory, 'bookmark.pdf');
    for (final (command, args) in [
      ('node', ['--input-type=module', '-e',
        "import {epub} from './scripts/cloud_browser_epub_fixture.mjs'; "
        "import {writeFileSync} from 'node:fs'; writeFileSync(process.argv[1],epub);", epub]),
      ('dart', ['server/test/pdf_fixture.dart', pdf]),
    ]) {
      final result = await Process.run(command, args);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }
    for (final path in [epub, pdf]) {
      final isPdf = path == pdf;
      final digest = md5.convert(await File(path).readAsBytes()).toString();
      final id = await phone.db.insert('tb_books', {
        'title': isPdf ? 'Bookmark PDF' : 'Bookmark EPUB',
        'file_path': 'file/${p.basename(path)}',
        'file_md5': digest, 'author': 'Synthetic', 'description': '',
        'cover_path': '', 'is_deleted': 0, 'rating': 0.0, 'group_id': 0,
        'last_read_position': '', 'reading_percentage': 0.0,
        'create_time': now.toIso8601String(), 'update_time': now.toIso8601String(),
      });
      final native = BookmarkModel(
        bookId: id, content: '上次原生书签',
        cfi: isPdf ? 'epubcfi(/6/2)' : 'epubcfi(/6/2!/4/2/1:12000)',
        chapter: 'First', percentage: isPdf ? 1/3 : .25,
        createTime: now, updateTime: now,
      );
      await phone.db.insert('tb_notes', native.toMap());
      await phone.db.insert('tb_notes', {
        ...native.toMap(),
        'content': '无法还原的旧书签',
        'color': '66CCFF',
        'cfi': isPdf ? 'epubcfi(/6/6)' : 'epubcfi(/6/2!/4/2/1:120)',
      });
    }
    final upload = await phone.sync(syncCovers: false);
    expect(upload.success, isTrue, reason: upload.errorMessage);
    expect(upload.booksUploaded, 2);
    const nearby = 'epubcfi(/6/4!/4/2,/1:8,/1:18)';
    final web = await Process.run('node', ['scripts/cloud_browser_bookmarks.mjs'],
        environment: {
          'ANX_BOOKMARK_COMMANDS': jsonEncode({
            'add': addBookmarkAnnotationCommand(id: 91, cfi: nearby),
            'remove': removeBookmarkAnnotationCommand(id: 91, cfi: nearby),
          }),
          'ANX_SYNTHETIC_PORT': Uri.parse(serverUrl).port.toString(),
          'ANX_SYNTHETIC_PW': masterPassword,
        });
    stdout.write(web.stdout);
    expect(web.exitCode, 0, reason: web.stderr.toString());
    final written = jsonDecode((web.stdout as String).split('BOOKMARK_RESULT=').last.trim());
    for (final device in [phone, desktop]) {
      final result = await device.sync(syncCovers: false, syncBookBlobs: false);
      expect(result.success, isTrue, reason: result.errorMessage);
      for (final format in ['EPUB', 'PDF']) {
        final book = (await device.db.query('tb_books',
            where: 'title=?', whereArgs: ['Bookmark $format'])).single;
        final rows = await device.db.query('tb_notes',
            where: 'book_id=? AND type=?', whereArgs: [book['id'], 'bookmark']);
        final bookmarks = bookmarksFromRows(rows.reversed.toList());
        expect(bookmarks.length, 3);
        if (format == 'EPUB') {
          expect(bookmarks.first.percentage, .25);
          expect(bookmarks[1].cfi, written['cfi']);
          expect(bookmarks[1].percentage, closeTo(written['fraction'], 1e-12));
          expect(bookmarks.last.percentage.isNaN, isTrue);
          expect(rows.singleWhere((r) => r['content'] == '无法还原的旧书签')['color'], '66CCFF');
        } else {
          for (var i = 0; i < bookmarks.length; i++) {
            expect(bookmarks[i].percentage, closeTo((i+1)/3, 1e-12));
            expect(bookmarks[i].cfi, 'epubcfi(/6/${2*(i+1)})');
          }
        }
        stdout.writeln('PASS ${device.name} $format recovered sorted native percentages '
            '${bookmarks.map((b) => b.percentage)}');
      }
    }
  },
      skip: Platform.environment['ANX_TEST_BOOKMARKS'] != '1' || !Platform.isLinux
          ? 'Set ANX_TEST_BOOKMARKS=1 with CHROME, PLAYWRIGHT and pdftoppm'
          : false,
      timeout: const Timeout(Duration(minutes: 4)));

  test(
      'CLI TXT through phone, real web and new desktop survives backup and restore',
      () async {
    final data = p.join(serverTempDir.path, 'handoff');
    final assets = {
      'font/书体.otf': 'assets/fonts/SourceHanSerifSC-Regular.otf',
      'bgimg/纸.jpg': 'assets/images/bgimg/bg1.jpg'
    };
    final samples = {
      '合成行记.TXT': '第一章 启程\n起始章节。\n第二章 山中\n手机已读到这里。\n第三章 归来\n网页新想法的原文。',
      '合成行记.txt': '第一章 开篇\n这是另一版本。',
      'CON.txt': 'Reserved file name'
    };
    Future<String> run(String dir, List<String> args) async {
      final r = await Process.run(
          'dart', ['bin/server.dart', '--data-dir', dir, ...args],
          workingDirectory: 'server');
      expect(r.exitCode, 0, reason: '$args: ${r.stderr} ${r.stdout}');
      return r.stdout as String;
    }

    for (final sample in samples.entries) {
      final file = File(p.join(serverTempDir.path, sample.key));
      await file.writeAsString(sample.value);
      await run(data, ['import-file', '--file', file.path]);
    }
    final url = serverUrl;
    final devices = <_TestDevice>[];
    Process? running;
    addTearDown(() async {
      serverUrl = url;
      for (final dev in devices) {
        await destroyDevice(dev);
      }
      if (running != null) await stopCloudTestServer(running);
    });
    (running, serverUrl) = await startServer('handoff');
    final digest = md5.convert(utf8.encode(samples.values.first)).toString();
    final key = 'md5:$digest';
    final seed = await createDevice('upload', 'web');
    devices.add(seed);
    for (final e in assets.entries) {
      await seed.client.uploadAsset(
          p.dirname(e.key), p.basename(e.key), await File(e.value).readAsBytes());
    }
    final image = File(assets['bgimg/纸.jpg']!).readAsBytesSync();
    final chat = {
      'id': 'sample-chat',
      'bookKey': key,
      'serviceId': 'local',
      'model': 'test',
      'updatedAt': 123000,
      'createdAt': 100000,
      'completed': true,
      'customTitle': '合成会话',
      'messages': [
        {
          'type': 'human',
          'content': {'type': 'text', 'content': '合成问题'}
        },
        {'type': 'ai', 'content': '合成回答', 'toolCalls': []},
        {
          'type': 'human',
          'content': {'type': 'image', 'data': base64Encode(image)}
        }
      ]
    };
    await seed.client.putAiHistory({
      'baseRevision': (await seed.client.getAiHistory())['revision'],
      'conversations': [chat]
    });
    Future<_TestDevice> fresh(String name, String platform) async {
      final dev = await createDevice(name, platform);
      devices.add(dev);
      final result = await dev.sync(syncBookBlobs: false, syncCovers: false);
      expect(result.success, true, reason: result.errorMessage);
      final rows = await dev.db.query('tb_books');
      expect(rows, hasLength(3));
      final history = (await dev.client.getAiHistory())['conversations']
          .singleWhere((c) => c['id'] == chat['id']);
      expect(history['bookKey'], key);
      expect(history['messages'].last['content']['data'], base64Encode(image));
      expect(rows.map((r) => r['file_path'].toString().toLowerCase()).toSet(),
          hasLength(3));
      for (final row in rows) {
        final id = row['file_md5'] as String;
        final path = syncFilePath(row['file_path'] as String, 'file');
        final dest = File(p.join(dev.rootDir.path, path));
        expect(dest.existsSync(), false);
        final info = (await CloudSyncEngine.loadCachedBookBlobs(
            dev.metaStore))['md5:$id']!;
        await dev.client.downloadBookFile(
            bookKey: 'md5:$id',
            destPath: dest.path,
            expectedSha256: info.fileSha256);
        expect(
            await matchesLibraryEdition(
                Book.mock()
                  ..filePath = path
                  ..md5 = id,
                dest),
            true);
      }
      await ReadingAssets(dev.client, dev.metaStore, dev.rootDir.path, () {})
          .sync(() {}, () {}, null);
      for (final e in assets.entries) {
        expect(
            sha256.convert(
                File(p.join(dev.rootDir.path, e.key)).readAsBytesSync()),
            sha256.convert(File(e.value).readAsBytesSync()));
      }
      return dev;
    }

    final phone = await fresh('handoffPhone', 'android');
    await phone.db.update(
        'tb_books',
        {
          'last_read_position': 'epubcfi(/6/4!/4/4/1:0)',
          'reading_percentage': 0.42,
          'update_time': DateTime.now().toUtc().toIso8601String()
        },
        where: 'file_md5=?',
        whereArgs: [digest]);
    expect((await phone.sync(syncBookBlobs: false, syncCovers: false)).success,
        true);
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mock.close(force: true));
    final requests = <Map>[];
    mock.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      requests.add(body);
      if (body['messages'].last['content'].toString().contains('@AI 解释这一段')) {
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write(
            'data: {"choices":[{"delta":{"reasoning_content":"PRIVATE_STEP","content":"**楼内回复**"}}]}\n\ndata: [DONE]\n\n');
        await req.response.close();
        return;
      }
      if (body['stream'] == false) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode(['甲。', '乙。'])
              }
            }
          ]
        }));
        await req.response.close();
        return;
      }
      req.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      req.response.write(
          'data: {"choices":[{"delta":{"content":"重回旅途 [1]。"}}]}\n\ndata: [DONE]\n\n');
      await req.response.close();
    });
    final config = await http.put(Uri.parse('$serverUrl/api/services/config'),
        headers: {
          'Authorization': 'Bearer ${phone.client.token}',
          'Content-Type': 'application/json',
          'X-Anx-Library': phone.client.libraryId,
          'X-Anx-Generation': phone.client.generation
        },
        body: jsonEncode({
          'ai': {
            'activeProviderId': 'local',
            'providers': [
              {
                'id': 'local',
                'name': 'Local',
                'protocol': 'openai',
                'model': 'local',
                'baseUrl': 'http://127.0.0.1:${mock.port}/v1'
              }
            ]
          }
        }));
    expect(config.statusCode, 200, reason: config.body);
    final port = Uri.parse(serverUrl).port;
    final web = await Process.run('node', [
      'scripts/cloud_browser_isolation.mjs'
    ], environment: {
      if (Platform.isLinux) 'FONTCONFIG_FILE': '/etc/fonts/fonts.conf',
      'ANX_SYNTHETIC_PORT': '$port',
      'ANX_SYNTHETIC_BOOK': key,
      'ANX_SYNTHETIC_PW': masterPassword
    });
    stdout.writeln(web.stdout);
    expect(web.exitCode, 0, reason: '${web.stderr}');
    Future<String> verify(_TestDevice dev) async {
      final book = (await dev.db
              .query('tb_books', where: 'file_md5=?', whereArgs: [digest]))
          .single;
      final loc = book['last_read_position'].toString();
      expect(loc, startsWith('epubcfi(/6/6'));
      final rows = await dev.db
          .query('tb_notes', where: 'book_id=?', whereArgs: [book['id']]);
      expect(rows.where((n) => n['type'] == 'highlight').single['content'],
          '网页新想法的原文。');
      final notes = rows
          .where((n) => NoteTypeCodec.isThought(n['type'] as String))
          .toList();
      expect(notes, hasLength(4));
      expect(notes.map((n) => n['reader_note']),
          unorderedEquals(['网页离线想法', '网页第二条想法', '@AI 解释这一段', '**楼内回复**']));
      final question =
          notes.singleWhere((n) => n['reader_note'] == '@AI 解释这一段');
      final reply = notes.singleWhere((n) => n['reader_note'] == '**楼内回复**');
      expect(NoteTypeCodec.isAiThought(reply['type'] as String), true);
      expect(NoteTypeCodec.replyTo(reply['type'] as String),
          NoteTypeCodec.thoughtId(question['type'] as String));
      expect(notes.every((n) => n['content'] == '网页新想法的原文。'), true);
      expect(
          (await dev.db.query('tb_reading_time',
              where: 'book_id=?', whereArgs: [book['id']])),
          isNotEmpty);
      return loc;
    }

    expect(requests, hasLength(3));
    final discussion = requests.first['messages'].last['content'];
    expect(discussion, contains('网页离线想法'));
    expect(discussion, contains('网页第二条想法'));
    expect(requests[1]['messages'].last['content'], contains('网页新想法的原文。'));
    expect(requests.last['messages'].last['content'],
        contains('["Alpha.","Beta."]'));
    final bundle = await phone.client.getAiHistory();
    Map<String, dynamic> turn(Map data) =>
        data['conversations'].singleWhere((c) => c['id'] != chat['id']);
    final original = turn(bundle);
    final parsed = AiChatHistoryEntry.fromSyncJson(original);
    expect(parsed.evidence[1]?.citations.single.snapshot, '网页新想法的原文。');
    final bookRow = (await phone.db
            .query('tb_books', where: 'file_md5=?', whereArgs: [digest]))
        .single;
    final file = p.join(phone.rootDir.path,
        syncFilePath(bookRow['file_path'] as String, 'file'));
    final passage = (await extractEpub(file))
        .singleWhere((p) => p.text.contains('网页新想法的原文。'));
    final actual = BookCitation.match(1, passage, '新想法');
    final follow = AiChatHistoryEntry.fromSyncJson({
      ...original,
      'evidence': {
        ...original['evidence'],
        '3': BookEvidence(scope: 'whole', citations: [actual]).toJson()
      },
      'updatedAt': original['updatedAt'] + 1000,
      'messages': [
        ...original['messages'],
        {
          'type': 'human',
          'content': {'type': 'text', 'content': '手机追问'}
        },
        {'type': 'ai', 'content': '手机回答'}
      ]
    });
    await phone.client.putAiHistory({
      'baseRevision': bundle['revision'],
      'conversations': [
        for (final c in bundle['conversations'])
          if (c['id'] == chat['id']) c else {...follow.toJson(), 'bookKey': key}
      ]
    });
    final headers = {
      'Authorization': 'Bearer ${phone.client.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': phone.client.libraryId,
      'X-Anx-Generation': phone.client.generation
    };
    final list = await http.get(Uri.parse('$serverUrl/api/ai/sessions'),
        headers: headers);
    final webSession = jsonDecode(list.body)['sessions']
        .singleWhere((s) => s['id'] == original['id']);
    final ref =
        webSession['messages'][3]['citations'].single['nativeRef'] as Map;
    Future<http.Response> resolve(Map r) =>
        http.post(Uri.parse('$serverUrl/api/ai/citation'),
            headers: headers, body: jsonEncode(r));
    final previewReply = await resolve(ref);
    expect(previewReply.statusCode, 200, reason: previewReply.body);
    expect(jsonDecode(previewReply.body)['excerpt'], '新想法');
    expect(jsonDecode(previewReply.body)['locator'], actual.locator);
    expect((await resolve({...ref, 'revision': 0})).statusCode, 409);
    expect((await resolve({...ref, 'position': 2})).statusCode, 404);
    stdout.writeln(
        'PASS native EPUB citation verified by web against exact passage, stale revision and wrong message refused');
    final desktop = await fresh('handoffPC', 'windows');
    Future<void> checkChat(_TestDevice dev) async {
      final doc = turn(await dev.client.getAiHistory());
      expect(doc['bookKey'], key);
      expect(doc['messages'], hasLength(4));
      expect(doc['messages'][2]['content']['content'], '手机追问');
      expect(doc['messages'][3]['content'], '手机回答');
      expect(
          AiChatHistoryEntry.fromSyncJson(doc)
              .evidence[1]
              ?.citations
              .single
              .snapshot,
          '网页新想法的原文。');
    }

    await checkChat(desktop);
    stdout.writeln(
        'PASS browser question and saved excerpt continued by native mobile codec and reopened by desktop client');
    final loc = await verify(desktop);
    expect((await phone.sync(syncBookBlobs: false, syncCovers: false)).success,
        true);
    expect(await verify(phone), loc);
    await stopCloudTestServer(running);
    running = null;
    await run(data, ['backup', '--to', '$data-backup']);
    await run('$data-restored', ['restore', '--from', '$data-backup']);
    (running, serverUrl) = await startServer('handoff-restored');
    final empty = await fresh('emptyPC', 'windows');
    await checkChat(empty);
    expect(empty.client.libraryId, phone.client.libraryId);
    expect(empty.client.generation, isNot(phone.client.generation));
    // Real recovery uses another temporary port. Check that the generation
    // alone isolates local folders when a deployment keeps its original URL.
    expect(LibraryWorkspace.identity({
      ...empty.client.config,
      'url': phone.client.baseUrl,
    }), isNot(LibraryWorkspace.identity(phone.client.config)));
    expect(await verify(empty), loc);
    stdout.writeln(
        'PASS new desktop, original phone and empty restored library share chapter, four posts, time, assets and chat attachment');
  },
      skip: Platform.environment['CHROME'] == null || !Platform.isLinux
          ? 'Set CHROME for the local browser integration'
          : false,
      // Single-file imports, serve, backup and restore run multiple cold Dart CLIs.
      // Keep individual browser checks and server startup deadlines bounded.
      timeout: const Timeout(Duration(minutes: 12)));
}
