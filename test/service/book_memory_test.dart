import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/book_memory_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_engine.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _book = '0123456789abcdef0123456789abcdef';
const _another = 'abcdefabcdefabcdefabcdefabcdefab';
const _chapter = 'summary:v1:chapter1.xhtml';

class _Server implements SyncClientBase {
  final files = <String, Uint8List>{};
  final requests = <String>[];
  Future<void> Function()? onPut;

  @override
  Future<void> mkdirAll(String path) async {}

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    final devices = files.keys.map((key) => key.split('/')[3]).toSet();
    return [
      for (final id in devices)
        RemoteFile(path: '$path/$id', name: id, isDir: true),
    ];
  }

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    requests.add('GET $remotePath');
    return files[remotePath];
  }

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(
    String remotePath,
    Uint8List data, {
    CancelToken? cancelToken,
  }) async {
    requests.add('PUT $remotePath');
    await onPut?.call();
    files[remotePath] = data;
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late BookMemory a;
  late BookMemory b;
  late _Server server;

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    temp = await Directory.systemTemp.createTemp('book_memory_test');
    a = BookMemory(dbPathOverride: p.join(temp.path, 'memory-a.db'));
    b = BookMemory(dbPathOverride: p.join(temp.path, 'memory-b.db'));
    server = _Server();
  });

  tearDown(() async {
    await a.close();
    await b.close();
    await temp.delete(recursive: true);
  });

  test('legacy viewer ignores other local entries and empty storage', () async {
    expect(await a.hasSavedSummaries(), isFalse);
    await a.write(_book, 'not-a-summary', 'Private');
    expect(await a.hasSavedSummaries(), isFalse);
    await a.write(_book, _chapter, 'Legacy');
    expect(await a.hasSavedSummaries(), isTrue);
    expect(await a.savedSummaries(), [(bookKey: _book, text: 'Legacy')]);
  });

  test('cache survives reopen and isolates books, prompt versions and kinds',
      () async {
    expect(await a.read(_book, _chapter), isNull);
    await Future.wait([
      a.write(_book.toUpperCase(), _chapter, 'Chapter one'),
      a.write(_book, 'term:Alice', 'Alice'),
      a.write(_book, 'entity:Alice', '{"firstSeen":1}'),
      a.write(_another, _chapter, 'Other book'),
    ]);
    final before = await a.revisions();
    await a.write(_book, _chapter, 'Chapter one');
    await a.write(_book, _chapter, ' ');
    await a.close();
    expect(await a.read(_book, _chapter), 'Chapter one');
    expect(await a.read(_book, 'summary:v2:chapter1.xhtml'), isNull);
    expect(await a.read(_book, 'term:Alice'), 'Alice');
    expect(await a.read(_book, 'entity:Alice'), '{"firstSeen":1}');
    expect(await a.read(_another, _chapter), 'Other book');
    expect(await a.revisions(), before);
  });

  test('equal timestamps converge, older entries cannot undo a local edit',
      () async {
    const first = {_chapter: (updatedAt: 123, value: 'A')};
    const second = {_chapter: (updatedAt: 123, value: 'B')};
    await a.merge(_book, first);
    await b.merge(_book, second);
    await a.merge(_book, second);
    await b.merge(_book, first);
    expect(await a.read(_book, _chapter), 'B');
    expect(await b.read(_book, _chapter), 'B');
    await b.write(_book, _chapter, 'New');
    await b.merge(_book, second);
    expect(await b.read(_book, _chapter), 'New');
  });

  test('failed uploads retry and edits during a PUT are sent on the next pass',
      () async {
    await a.write(_book, _chapter, 'Initial');
    await a.write(_another, _chapter, 'Out of scope');
    Future<Map<String, String>> push() => BookMemorySync.run(
          client: server,
          memory: a,
          localDeviceId: 'a',
          remoteHashes: {},
          bookKeys: {_book},
        );
    server.onPut = () async => throw const SocketException('Interrupted');
    expect(await push(), isEmpty);
    expect(server.files, isEmpty);
    server.onPut = () => a.write(_book, _chapter, 'While uploading');
    final first = await push();
    expect(first.keys, [_book]);
    expect(utf8.decode(server.files.values.single), contains('Initial'));
    server.onPut = null;
    final second = await push();
    expect(second[_book], isNot(first[_book]));
    expect(
        utf8.decode(server.files.values.single), contains('While uploading'));
    server.requests.clear();
    expect(await push(), second);
    expect(server.requests, isEmpty);
  });

  test('a corrupt download is retried and reset preserves the local cache',
      () async {
    await a.write(_book, _chapter, 'From phone');
    final hashes = await BookMemorySync.run(
      client: server,
      memory: a,
      localDeviceId: 'phone',
      remoteHashes: {},
      bookKeys: {_book},
    );
    final path = server.files.keys.single;
    final valid = server.files[path]!;
    server.files[path] = Uint8List.fromList(utf8.encode('truncated'));
    Future<Map<String, String>> pull() => BookMemorySync.run(
          client: server,
          memory: b,
          localDeviceId: 'tablet',
          remoteHashes: {'phone': hashes},
          bookKeys: {_book},
        );
    expect(await pull(), isEmpty);
    expect(await b.read(_book, _chapter), isNull);
    server.files[path] = valid;
    expect(await pull(), hashes);
    await b.resetSyncState();
    expect(await b.read(_book, _chapter), 'From phone');
    server.requests.clear();
    expect(await pull(), hashes);
    expect(server.requests, [
      'GET $path',
      'PUT anx/sync_v2/devices/tablet/book_memory/$_book.json'
    ]);
  });

  test('Sync v2 opt-in merges chapters and transfers only changed books',
      () async {
    expect(Prefs().syncBookMemory, isFalse);
    expect(const SyncV2Options().syncBookMemory, isFalse);
    Future<Future<void> Function(bool)> device(
        String id, BookMemory memory) async {
      final meta =
          SyncMetaStore(dbPathOverride: p.join(temp.path, 'meta-$id.db'));
      addTearDown(meta.close);
      final db = await databaseFactoryFfi.openDatabase(
        p.join(temp.path, 'app-$id.db'),
        options: OpenDatabaseOptions(
          version: currentDbVersion,
          onCreate: (db, version) =>
              DBHelper().onUpgradeDatabase(db, 0, version),
        ),
      );
      addTearDown(db.close);
      final engine = SyncV2Engine(metaStore: meta, bookMemory: memory);
      if (id == 'a') {
        for (final md5 in [_book, _another]) {
          await db.insert('tb_books', {
            'title': 'Test $md5',
            'file_path': 'file/$md5.epub',
            'cover_path': 'cover/$md5.jpg',
            'author': 'Author',
            'file_md5': md5,
            'is_deleted': 0,
            'group_id': 0,
            'create_time': '2026-01-01',
            'update_time': '2026-01-01',
            'last_read_position': '',
            'reading_percentage': 0.0,
            'rating': 0.0,
          });
        }
      }
      return (enabled) async {
        final result = await engine.runMetadataSync(
          client: server,
          localDb: db,
          options: SyncV2Options(
            enableCalibreBridge: false,
            computeMissingMd5: false,
            syncBookMemory: enabled,
          ),
        );
        expect(result.success, isTrue, reason: result.errorMessage);
      };
    }

    final syncA = await device('a', a);
    final syncB = await device('b', b);
    await a.write(_book, _chapter, 'One');
    await a.write(_another, _chapter, 'Other');
    await syncA(false);
    expect(server.files.keys.where((path) => path.contains('book_memory/')),
        isEmpty);
    await syncA(true);
    expect(server.files.keys.where((path) => path.contains('book_memory/')),
        hasLength(2));
    server.requests.clear();
    await syncB(false);
    expect(await b.read(_book, _chapter), isNull);
    expect(server.requests.where((path) => path.contains('book_memory/')),
        isEmpty);
    await b.write(_book, 'summary:v1:chapter2.xhtml', 'Two');
    await syncB(true);
    expect(await b.read(_book, _chapter), 'One');
    expect(await b.read(_another, _chapter), 'Other');
    await syncA(true);
    expect(await a.read(_book, 'summary:v1:chapter2.xhtml'), 'Two');
    await syncB(true);
    server.requests.clear();
    await syncA(true);
    await syncB(true);
    expect(server.requests.where((path) => path.contains('book_memory/')),
        isEmpty);
    await a.write(_book, _chapter, 'Revised');
    await syncA(true);
    await syncB(true);
    expect(await b.read(_book, _chapter), 'Revised');
    expect(server.requests.where((path) => path.endsWith('$_another.json')),
        isEmpty);
  });
}
