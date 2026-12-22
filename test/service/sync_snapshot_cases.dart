part of 'sync_v2_and_font_fix_test.dart';

class _SnapshotServer extends _FakeSyncV2WebdavClient {
  final requests = <String>[];
  String? denyRead;
  int status = 401;

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    requests.add(remotePath);
    if (remotePath == denyRead) {
      final options = RequestOptions(path: remotePath);
      throw DioException(
          requestOptions: options,
          response: Response(requestOptions: options, statusCode: status));
    }
    return super.readBytes(remotePath);
  }

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) {
    requests.add(path);
    return super.writeBytesAtomic(path, data, cancelToken: cancelToken);
  }
}

void _snapshotCases(Directory Function() root) {
  late Database a, b;
  late SyncMetaStore ma, mb;
  late _SnapshotServer server;
  const alpha = 'anx/sync_v2/devices/alpha';
  const beta = 'anx/sync_v2/devices/beta';
  const defaults = SyncV2Options(computeMissingMd5: false);
  Future<SyncV2RunResult> run(Database db, SyncMetaStore meta,
          [SyncV2Options options = defaults]) =>
      SyncV2Engine(
        metaStore: meta,
        readLocalAiHistory: () async => [],
        replaceLocalAiHistory: (_) async {},
        readLocalPrefsBackup: () async => {
          'aiReadingPersona': {'type': 'string', 'value': 'local'}
        },
        applyLocalPrefsEntries: (_) async {},
      ).runMetadataSync(client: server, localDb: db, options: options);

  Future<void> sync(Database db, SyncMetaStore meta) async {
    final r = await run(db, meta);
    expect(r.success, isTrue, reason: r.errorMessage);
  }

  Future<void> connect() async {
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    await sync(b, mb);
  }

  Map<String, dynamic> read(String path) =>
      jsonDecode(utf8.decode(server.files[path]!)) as Map<String, dynamic>;
  void replace(String path, Object data) {
    server.files[path] = Uint8List.fromList(utf8.encode(jsonEncode(data)));
  }

  setUp(() async {
    server = _SnapshotServer();
    a = await _openTempAnxDb(p.join(root().path, 'a.db'));
    Directory(p.join(testDocumentsPathOverride!, 'databases'))
        .createSync(recursive: true);
    b = await DBHelper().database;
    ma = SyncMetaStore(dbPathOverride: p.join(root().path, 'ma.db'));
    mb = SyncMetaStore(dbPathOverride: p.join(root().path, 'mb.db'));
    addTearDown(a.close);
    addTearDown(DBHelper.close);
    addTearDown(ma.close);
    addTearDown(mb.close);
    await ma.setKv('device_id', 'alpha');
    await mb.setKv('device_id', 'beta');
    await ma.setDeviceName('Phone');
    await mb.setDeviceName('PC');
    await _insertBookRow(a,
        title: 'Book',
        filePath: 'file/book.epub',
        md5: 'one',
        position: 'start',
        percentage: .7);
  });

  test('216 removal freezes verified state, restore includes later writes',
      () async {
    await connect();
    await a.insert('tb_reading_time',
        {'book_id': 1, 'date': '2026-12-10', 'reading_time': 3600});
    await sync(a, ma);
    await sync(b, mb);
    final engine = SyncV2Engine(metaStore: mb);
    await engine.setRetired(server, 'alpha', remove: true);
    await engine.setRetired(server, 'alpha', remove: true);
    expect(await RetiredDevices.cached(mb), {'alpha': 'Phone'});
    expect((await run(a, ma)).report.errors[SyncV2Module.library],
        SyncFailure.removed);
    expect(server.files, contains('$alpha/state.json'));
    final manifest = read('$alpha/manifest.json');
    final state = read('$alpha/state.json');
    final times = state['ownReadingTime'] as Map;
    times[times.keys.single] = 3900;
    manifest['stateHash'] =
        DeviceStateSnapshot.fromJson(state).computeSemanticHash();
    replace('$alpha/state.json', state);
    replace('$alpha/manifest.json', manifest);
    final db = await _openTempAnxDb(p.join(root().path, 'new.db'));
    final mc =
        SyncMetaStore(dbPathOverride: p.join(root().path, 'new-meta.db'));
    addTearDown(db.close);
    addTearDown(mc.close);
    await mc.setKv('device_id', 'gamma');
    await sync(db, mc);
    expect((await db.query('tb_reading_time')).single['reading_time'], 3600);
    expect((await db.query('tb_books')).single['title'], 'Book');
    await sync(b, mb);
    expect((await b.query('tb_reading_time')).single['reading_time'], 3600);
    await engine.setRetired(server, 'alpha', remove: false);
    await sync(db, mc);
    expect((await db.query('tb_reading_time')).single['reading_time'], 3900);
    expect(await RetiredDevices.cached(mc), isEmpty);
    await sync(a, ma);
  });

  test(
      '216 same-name devices keep cleared time when both retire and one returns',
      () async {
    const day = '2026-12-10';
    final c = await _openTempAnxDb(p.join(root().path, 'third.db'));
    final mc =
        SyncMetaStore(dbPathOverride: p.join(root().path, 'third-meta.db'));
    addTearDown(c.close);
    addTearDown(mc.close);
    await mc.setKv('device_id', 'gamma');
    await mb.setDeviceName('Phone');
    await connect();
    await a.insert(
        'tb_reading_time', {'book_id': 1, 'date': day, 'reading_time': 100});
    await sync(a, ma);
    await sync(b, mb);
    await ReadingTimeEdit.delete(b,
        bookId: 1,
        period: ReadingPeriod(DateTime.parse(day), ChartMode.week),
        expectedSeconds: 100);
    // Alpha had not seen the deletion when it read for 30 more seconds.
    await a.rawUpdate('UPDATE tb_reading_time SET reading_time=130');
    await sync(b, mb);
    await sync(a, ma);
    await sync(c, mc);
    final engine = SyncV2Engine(metaStore: mc);
    await engine.setRetired(server, 'beta', remove: true);
    await engine.setRetired(server, 'alpha', remove: true);
    expect(
        await RetiredDevices.cached(mc), {'alpha': 'Phone', 'beta': 'Phone'});
    await sync(c, mc);
    expect((await c.query('tb_reading_time')).single['reading_time'], 30);

    final d = await _openTempAnxDb(p.join(root().path, 'fourth.db'));
    final md =
        SyncMetaStore(dbPathOverride: p.join(root().path, 'fourth-meta.db'));
    addTearDown(d.close);
    addTearDown(md.close);
    await md.setKv('device_id', 'delta');
    await sync(d, md);
    expect((await d.query('tb_reading_time')).single['reading_time'], 30);
    await engine.setRetired(server, 'alpha', remove: false);
    await sync(a, ma);
    await sync(d, md);
    expect(await RetiredDevices.cached(md), {'beta': 'Phone'});
    expect((await d.query('tb_reading_time')).single['reading_time'], 30);
  });

  test('216 interrupted retirement cannot hide an unreadable archive',
      () async {
    await connect();
    final engine = SyncV2Engine(metaStore: mb);
    final entry = DeviceManifest.fromJson(read('$alpha/manifest.json'));
    final path = RetiredDevices.archive(entry);
    server.denyRead = path;
    await expectLater(engine.setRetired(server, 'alpha', remove: true),
        throwsA(isA<DioException>()));
    expect(server.files, isNot(contains(RetiredDevices.path)));
    server.denyRead = null;
    await engine.setRetired(server, 'alpha', remove: true);
    expect(await RetiredDevices.cached(mb), contains('alpha'));
    final registry = server.files.remove(RetiredDevices.path)!;
    expect((await run(b, mb)).success, isFalse);
    server.files[RetiredDevices.path] = registry;
    await sync(b, mb);
  });

  test(
      '216 old library migration previews exact download and never uploads a db',
      () async {
    const path = 'anx/database7.db';
    await _insertBookRow(b,
        title: 'Old', filePath: 'file/old.epub', md5: 'old');
    final bytes =
        await File(await DBHelper.prepareUploadSnapshot()).readAsBytes();
    await server.writeBytes(path, bytes);
    await expectLater(
        LegacyLibrary.check(server, ma), throwsA(isA<LegacyLibrary>()));
    var restores = 0;
    bool valid = true;
    Future<bool> migrate(bool accept, {bool expire = false}) =>
        LegacyLibrary.migrate(server, ma,
            current: () => valid,
            preview: (file) async {
              expect(await File(file).readAsBytes(), bytes);
              valid = !expire;
              return accept;
            },
            restore: (file) async {
              expect(await File(file).readAsBytes(), bytes);
              restores++;
            },
            useLocal: false);
    expect(await migrate(false), isFalse);
    await expectLater(migrate(true, expire: true),
        throwsA(isA<SyncPreconditionFailedException>()));
    expect(restores, 0);
    valid = true;
    expect(await migrate(true), isTrue);
    expect(restores, 1);
    expect(await LegacyLibrary.pending(ma), isNull);
    await LegacyLibrary.check(server, ma);
    expect(server.files[path], bytes);
    await sync(a, ma);
    await LegacyLibrary.check(server, mb);
    expect(await LegacyLibrary.pending(mb), isNull);
  });

  test(
      '216 ignore legacy db explicitly, retry corrupt download without publishing',
      () async {
    await server.writeBytes('anx/database7.db', Uint8List(20));
    await expectLater(
        LegacyLibrary.check(server, ma), throwsA(isA<LegacyLibrary>()));
    Future<bool> migrate(bool local) => LegacyLibrary.migrate(server, ma,
        current: () => true,
        preview: (_) async => fail('invalid preview'),
        restore: (_) async => fail('invalid restore'),
        useLocal: local);
    await expectLater(migrate(false), throwsFormatException);
    expect(await LegacyLibrary.pending(ma), 'database7.db');
    expect(await migrate(true), isTrue);
    await sync(a, ma);
    expect(server.files['anx/database7.db'], Uint8List(20));
  });
  test(
      '216 legacy import restores the old local library if reopening fails and can retry',
      () async {
    const remote = 'anx/database7.db';
    await _insertBookRow(b,
        title: 'Imported', filePath: 'file/import.epub', md5: 'import');
    final bytes =
        await File(await DBHelper.prepareUploadSnapshot()).readAsBytes();
    await server.writeBytes(remote, bytes);
    await b.update('tb_books', {'title': 'On this device'});
    await expectLater(
        LegacyLibrary.check(server, mb), throwsA(isA<LegacyLibrary>()));
    Future<bool> migrate(bool injectFailure) async {
      return LegacyLibrary.migrate(server, mb,
          current: () => true,
          useLocal: false,
          preview: (file) async {
            await DatabaseSyncManager.compareBackup(b, file);
            return true;
          },
          restore: (file) async {
            final path = b.path;
            await DatabaseSyncManager.retainBeforeRestore();
            var fail = injectFailure;
            final result = await DatabaseSyncManager.replaceDatabaseSafely(
                sourceDbPath: file,
                localDbPath: path,
                remapLocalTranslations: true,
                openDatabaseFn: () async {
                  if (fail) {
                    fail = false;
                    throw StateError('injected reopen failure');
                  }
                  b = await DBHelper().initDB();
                });
            if (!result.isSuccess) throw StateError('replacement rejected');
          });
    }

    await expectLater(migrate(true), throwsStateError);
    expect((await b.query('tb_books')).single['title'], 'On this device');
    expect(await LegacyLibrary.pending(mb), 'database7.db');
    expect(await migrate(false), isTrue);
    expect((await b.query('tb_books')).single['title'], 'Imported');
    final backup = (await DatabaseSyncManager.getAvailableBackups()).first;
    final db = await databaseFactoryFfi.openDatabase(backup,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      expect((await db.query('tb_books')).single['title'], 'On this device');
    } finally {
      await db.close();
    }
    expect(server.files[remote], bytes);
    expect(await LegacyLibrary.pending(mb), isNull);
  });

  for (final (prior, extra, remove) in [
    (0, 0, false),
    (0, 30, false),
    (240, 0, false),
    (240, 30, false),
    (240, 30, true)
  ]) {
    test(
        '216 interrupted clock commit prior $prior, extra $extra, delete $remove',
        () async {
      await connect();
      if (prior > 0) {
        await b.insert('tb_reading_time',
            {'book_id': 1, 'date': '2026-12-10', 'reading_time': prior});
        await sync(b, mb);
        await sync(a, ma);
      }
      if (prior == 0) {
        await a.insert('tb_reading_time',
            {'book_id': 1, 'date': '2026-12-10', 'reading_time': 3600});
      } else {
        await a.rawUpdate(
            'UPDATE tb_reading_time SET reading_time=reading_time+3600');
      }
      await sync(a, ma);
      final metaPath = p.join(root().path, 'mb.db');
      Future<void> alter(String sql) async {
        await mb.close();
        final db = await databaseFactoryFfi.openDatabase(metaPath);
        try {
          await db.execute(sql);
        } finally {
          await db.close();
        }
      }

      await alter(
          "CREATE TRIGGER reject_time BEFORE INSERT ON reading_time_applied BEGIN SELECT RAISE(ABORT,'test failure'); END");
      expect((await run(b, mb)).success, false);
      expect((await b.query('tb_reading_time')).single['reading_time'],
          prior + 3600);
      await DBHelper.close();
      b = await DBHelper().database;
      if (remove) {
        await ReadingTimeEdit.delete(b,
            bookId: 1,
            period: ReadingPeriod(DateTime(2026, 12, 10), ChartMode.week),
            expectedSeconds: prior + 3600);
        await b.insert('tb_reading_time',
            {'book_id': 1, 'date': '2026-12-10', 'reading_time': extra});
      } else {
        await b.rawUpdate(
            'UPDATE tb_reading_time SET reading_time=reading_time+?', [extra]);
      }
      await alter('DROP TRIGGER reject_time');
      await sync(b, mb);
      await sync(a, ma);
      await sync(b, mb);
      for (final db in [a, b]) {
        expect((await db.query('tb_reading_time')).single['reading_time'],
            (remove ? 0 : prior + 3600) + extra);
      }
    });
  }

  test(
      'invalid peers block the entire library but independent documents retry once',
      () async {
    await connect();
    await a.update('tb_books', {'title': 'Changed on phone'});
    await sync(a, ma);
    await _insertBookRow(b,
        title: 'Local', filePath: 'file/new.epub', md5: 'two');
    final before = Map.of(server.etags);
    final intact = server.files['$alpha/state.json']!;
    final oldCache = (await mb.loadRemoteDevices())['alpha']!;
    replace('$alpha/state.json', read('$alpha/state.json')..['books'] = {});
    const broken = 'anx/sync_v2/devices/broken';
    await server.writeBytes('$broken/manifest.json',
        Uint8List.fromList(utf8.encode('{"private text')));
    Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    Prefs().saveWebdavStatus(true);
    final account = ReadingData.account!;
    await ReadingData.roles.enable(account, true);
    await CompanionCatalog.save(
        skill: false, draft: (name: 'new role', body: 'private text'));
    final options = SyncV2Options(
        syncAiHistory: true,
        syncGeneralSettings: true,
        computeMissingMd5: false,
        readingAccount: account,
        readingData: {ReadingData.roles});
    final bad = await run(b, mb, options);
    expect(bad.report.failedModules, {SyncV2Module.library});
    expect(bad.report.failedDevices,
        {'alpha': SyncFailure.data, 'broken': SyncFailure.data});
    expect(bad.report.partial, true);
    expect(bad.canSyncFiles, false);
    expect(bad.localDbUpdated, false);
    expect(bad.report.uploaded, {SyncV2Module.settings, SyncV2Module.roles});
    for (final m in [
      SyncV2Module.aiHistory,
      SyncV2Module.manifest,
    ]) {
      expect(bad.report.modules[m], SyncV2Status.skipped);
    }
    expect(server.etags['$beta/state.json'], before['$beta/state.json']);
    expect(server.etags['$beta/manifest.json'], before['$beta/manifest.json']);
    expect(server.files, isNot(contains('anx/database7.db')));
    expect((await b.query('tb_books', where: 'id=1')).single['title'], 'Book');
    expect((await mb.loadRemoteDevices())['alpha']!.cachedStateJson,
        oldCache.cachedStateJson);
    await bad.report.save(mb);
    await mb.close();
    expect(
        (await SyncV2Report.load(mb))!.failedDevices, bad.report.failedDevices);
    expect((await mb.reportHistory()).single, isNot(contains('private text')));
    server.files['$alpha/state.json'] = intact;
    await server.remove('$broken/manifest.json');
    final retry = await run(b, mb, options);
    expect(retry.success, true, reason: retry.errorMessage);
    expect(retry.canSyncFiles, true);
    expect(retry.report.uploaded, isNot(contains(SyncV2Module.roles)));
    expect(retry.report.uploaded, isNot(contains(SyncV2Module.settings)));
    expect((await b.query('tb_books', where: 'id=1')).single['title'],
        'Changed on phone');
    expect(read('$beta/manifest.json')['settingsHash'], isNotEmpty);
    await sync(a, ma);
    expect(await a.query('tb_books'), hasLength(2));
  });

  test('a broken local table leaves authorized settings independent', () async {
    await connect();
    final old = Map.of(server.etags);
    await b.execute('DROP TABLE tb_notes');
    final result = await run(
        b,
        mb,
        const SyncV2Options(
            syncGeneralSettings: true, computeMissingMd5: false));
    expect(result.report.failedModules, {SyncV2Module.library});
    expect(result.report.uploaded, {SyncV2Module.settings});
    expect(result.report.failedDevices, isEmpty);
    expect(result.canSyncFiles, false);
    expect(server.etags['$beta/state.json'], old['$beta/state.json']);
    expect(server.etags['$beta/manifest.json'], old['$beta/manifest.json']);
  });

  test('valid cache avoids GET, damaged cache gets repaired or stops the merge',
      () async {
    await connect();
    server.requests.clear();
    await ma.setDeviceName('New phone');
    await sync(a, ma);
    expect(server.requests, isNot(contains('$alpha/state.json')));
    await sync(b, mb);
    expect(server.requests, isNot(contains('$alpha/state.json')));
    final cached = (await mb.loadRemoteDevices())['alpha']!;
    expect(cached.deviceName, 'New phone');
    final damaged = CachedRemoteDevice(
        deviceId: cached.deviceId,
        deviceName: cached.deviceName,
        platform: cached.platform,
        lastSeenAt: cached.lastSeenAt,
        stateHash: cached.stateHash,
        cachedStateJson: jsonEncode(read('$alpha/state.json')..['books'] = {}));
    await mb.upsertRemoteDevice(damaged);
    await sync(b, mb);
    expect(server.requests, contains('$alpha/state.json'));
    expect((await mb.loadRemoteDevices())['alpha']!.cachedStateJson,
        cached.cachedStateJson);
    await mb.upsertRemoteDevice(damaged);
    await server.remove('$alpha/state.json');
    final bad = await run(b, mb);
    expect(bad.report.failedDevices, {'alpha': SyncFailure.data});
    expect(bad.remoteStateUploaded, false);
    await server.remove('$alpha/manifest.json');
    expect(
        (await run(b, mb)).report.failedDevices, {'alpha': SyncFailure.data});
  });

  test(
      'legacy state without manifest must still contain complete, identifiable rows',
      () async {
    await sync(a, ma);
    final state = server.files['$alpha/state.json']!;
    await server.remove('$alpha/manifest.json');
    for (final change in <void Function(Map<String, dynamic>)>[
      (data) => data['deviceId'] = 'another',
      (data) => data['schemaVersion'] = 999,
      (data) => data['latestHlc'] = 'broken',
      (data) => data.remove('notes'),
      (data) => data['books']['md5:one'] = null,
      (data) => data['books']['md5:one']['bookKey'] = 'md5:other',
      (data) => data['books']['md5:one']['fileMd5'] = 'other',
      (data) => data['books']['md5:one']['deleteHlc'] = 'bad',
      (data) => data['books']['md5:one'].remove('progressHlc'),
      (data) => data['ownReadingTime'] = {'md5:one|2026-01-01': -10},
    ]) {
      server.files['$alpha/state.json'] = state;
      final data = read('$alpha/state.json');
      change(data);
      replace('$alpha/state.json', data);
      final bad = await run(b, mb);
      expect(bad.report.failedDevices, {'alpha': SyncFailure.data});
      expect(await b.query('tb_books'), isEmpty);
      expect(await mb.loadRemoteDevices(), isEmpty);
      expect(server.files, isNot(contains('$beta/state.json')));
    }
    server.files['$alpha/state.json'] = state;
    await sync(b, mb);
    expect((await b.query('tb_books')).single['title'], 'Book');
  });

  for (final (code, file, module) in [
    (401, 'manifest.json', SyncV2Module.library),
    (403, 'ai_history.json', SyncV2Module.aiHistory),
  ]) {
    test('$code on $file stops further requests and dependent tasks', () async {
      await sync(a, ma);
      server.status = code;
      server.denyRead = '$alpha/$file';
      final result = await run(
          b,
          mb,
          const SyncV2Options(
              computeMissingMd5: false,
              syncAiHistory: true,
              syncGeneralSettings: true));
      expect(result.report.errors, {module: SyncFailure.access});
      expect(
          result.report.modules[SyncV2Module.settings], SyncV2Status.skipped);
      expect(result.accessDenied, true);
      expect(result.canSyncFiles, false);
      expect(server.requests.last, server.denyRead);
      expect(server.files, isNot(contains('$beta/manifest.json')));
    });
  }

  test('reset tracking after a failed upload keeps local note deletions',
      () async {
    await a.insert('tb_notes', {
      'book_id': 1,
      'content': 'Old note',
      'cfi': 'note',
      'chapter': 'Ch',
      'type': 'highlight',
      'color': 'FFFF00',
      'reader_note': 'removed',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00',
    });
    await connect();
    expect(await b.query('tb_notes'), hasLength(1));
    await b.delete('tb_notes');
    server.failWrites.add('state.json');
    expect((await run(b, mb)).success, false);
    server.failWrites.clear();
    await mb.resetSyncState();
    await mb.close();
    await sync(b, mb);
    await sync(a, ma);
    for (final db in [a, b]) {
      expect(await db.query('tb_notes'), isEmpty);
      expect(await db.query('tb_books'), hasLength(1));
    }
  });

  test('reset tracking retains native seconds, clears and offline increments',
      () async {
    await connect();
    const day = '2026-12-10';
    Future<void> readTime(Database db, int seconds) async {
      await db.insert('tb_reading_time',
          {'book_id': 1, 'date': day, 'reading_time': seconds});
    }

    Future<int> seconds(Database db) async => (await db.rawQuery(
            'SELECT COALESCE(SUM(reading_time), 0) AS total FROM tb_reading_time'))
        .single['total'] as int;
    await readTime(a, 100);
    await sync(a, ma);
    await sync(b, mb);
    await mb.resetSyncState();
    await mb.close();
    expect(await mb.loadRemoteDevices(), isEmpty);
    await sync(b, mb);
    expect(await seconds(b), 100);
    final edit = await ReadingTimeEdit.delete(b,
        bookId: 1,
        period: ReadingPeriod(DateTime.parse(day), ChartMode.week),
        expectedSeconds: 100);
    server.failWrites.add('state.json');
    expect((await run(b, mb)).success, false);
    server.failWrites.clear();
    await mb.resetSyncState();
    await mb.close();
    await readTime(a, 30);
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    for (final db in [a, b]) {
      expect(await seconds(db), 30);
      expect(await db.query('tb_books'), hasLength(1));
    }
    await edit.undo(b);
    await sync(b, mb);
    await sync(a, ma);
    await sync(b, mb);
    for (final db in [a, b]) {
      expect(await seconds(db), 130);
    }
  });

  test('progress notice credits the reader, even through an earlier relay',
      () async {
    final c = await _openTempAnxDb(p.join(root().path, 'c.db'));
    final mc = SyncMetaStore(dbPathOverride: p.join(root().path, 'mc.db'));
    addTearDown(c.close);
    addTearDown(mc.close);
    await mc.setKv('device_id', 'gamma');
    await connect();
    await sync(c, mc);
    await b.update('tb_books', {
      'last_read_position': 'reread',
      'reading_percentage': .1,
      'update_time': DateTime.now().toIso8601String(),
    });
    await sync(b, mb);
    await sync(a, ma);
    // Alpha sorts first and relays the same winning revision as beta.
    final result = await run(c, mc);
    expect(result.success, true, reason: result.errorMessage);
    final notice = result.progressNotices.single;
    expect(notice.sourceDeviceName, 'PC');
    await result.report.save(mc);
    await mc.close();
    expect((await SyncV2Report.load(mc))!.changes.single.progressSource, 'PC');
    expect(notice.previousPercentage, .7);
    expect(notice.syncedPercentage, .1);
    expect((await c.query('tb_books')).single['last_read_position'], 'reread');
    expect((await run(c, mc)).progressNotices, isEmpty);
  });

  test(
      'report distinguishes colour only, changed text and a co-located bookmark',
      () async {
    for (final (type, cfi) in [
      ('highlight', 'shared'),
      ('highlight', 'second'),
      ('highlight', 'third'),
      ('highlight', 'fourth'),
      ('bookmark', 'shared'),
    ]) {
      await a.insert('tb_notes', {
        'book_id': 1,
        'content': 'Old quotation',
        'cfi': cfi,
        'chapter': 'Ch',
        'type': type,
        'color': 'FFFF00',
        if (type != 'bookmark') 'reader_note': 'Old handwritten comment',
        'create_time': '2026-01-01T10:00:00',
        'update_time': '2026-01-01T10:00:00',
      });
    }
    await connect();
    await a.update('tb_notes', {'color': '00AAFF'}, where: 'id=1');
    await a.update(
        'tb_notes', {'reader_note': 'New comment', 'color': '009900'},
        where: 'id=2');
    await a.update('tb_notes', {'reader_note': ''}, where: 'id=3');
    await a.update('tb_notes', {'content': 'New excerpt'}, where: 'id=4');
    await sync(a, ma);
    final result = await run(b, mb);
    expect(result.success, true, reason: result.errorMessage);
    expect(result.notesMerged, 4);
    await result.report.save(mb);
    await mb.close();
    final change = (await SyncV2Report.load(mb))!.changes.single;
    expect(change.noteColorsChanged, 1);
    expect(change.noteTextChanged, 3);
    expect(change.otherNotes, 0);
    expect((await mb.reportHistory()).single, isNot(contains('comment')));
    expect(await b.query('tb_notes', where: "cfi='shared'"), hasLength(2));
    final old = SyncBookChange.fromJson({'digest': 'previous', 'notes': 2});
    expect(old.otherNotes, 2);
    expect(old.progressSource, isNull);
    expect((await run(b, mb)).report.changes, isEmpty);
  });

  test('a title alone cannot prove the identity of a deleted edition',
      () async {
    await a.update('tb_books', {'file_md5': null, 'file_path': ''});
    await connect();
    await a.update('tb_books', {'is_deleted': 1});
    await sync(a, ma);
    final result = await run(b, mb);
    expect(result.report.errors, {SyncV2Module.library: SyncFailure.conflict});
    expect((await b.query('tb_books')).single['is_deleted'], 0);
    final review = (await DeletionReview.load(mb))!;
    expect(review.sources, ['Phone']);
    expect(review.titles, ['Book']);
    await review.choose(mb, keep: true);
    await sync(b, mb);
    await sync(a, ma);
    expect((await a.query('tb_books')).single['is_deleted'], 0);
    expect(await DeletionReview.load(mb), isNull);
  });

  test('deleting one same-title edition preserves the other and its bookmark',
      () async {
    final other = await _insertBookRow(a,
        title: 'Book', filePath: 'file/second.epub', md5: 'two');
    await a.insert('tb_notes', {
      'book_id': other,
      'content': 'edition two',
      'cfi': 'same',
      'chapter': 'Ch',
      'type': 'bookmark',
      'color': 'FFFF00',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00'
    });
    await connect();
    await a.update('tb_books', {'is_deleted': 1}, where: 'id=1');
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    for (final db in [a, b]) {
      final active = (await db.query('tb_books', where: 'is_deleted=0')).single;
      expect(active['file_md5'], 'two');
      expect((await db.query('tb_notes')).single['book_id'], active['id']);
    }
  });

  for (final change in [
    {'file_path': 'file/second.epub', 'file_md5': 'two'},
    {'is_deleted': 1},
    {'title': 'Edited while waiting'},
  ]) {
    test('late reply cannot overwrite a concurrent ${change.keys.first} edit',
        () async {
      await connect();
      await a.update('tb_books', {'author': 'remote'});
      await sync(a, ma);
      server.afterLocalRead = () async {
        await b.update('tb_books', change);
      };
      final old = Map.of(server.etags);
      final result = await run(b, mb);
      expect(
          result.report.errors, {SyncV2Module.library: SyncFailure.conflict});
      expect(server.etags, old);
      final live = (await b.query('tb_books')).single;
      for (final entry in change.entries) {
        expect(live[entry.key], entry.value);
      }
    });
  }
}
