part of 'sync_v2_and_font_fix_test.dart';

void _safetyCases(Directory Function() root,
    _FakeSyncV2WebdavClient Function() client, ProviderContainer container) {
  late Directory tempRoot;
  late _FakeSyncV2WebdavClient server;
  setUp(() {
    tempRoot = root();
    server = client();
  });
  Future<SyncV2RunResult> pass(Database d, SyncMetaStore m) =>
      SyncV2Engine(metaStore: m).runMetadataSync(
          client: server,
          localDb: d,
          options: const SyncV2Options(
              enableCalibreBridge: false, computeMissingMd5: false));

  test('only a pre-v7 library may omit groups, no missing core tables',
      () async {
    final a = await _openTempAnxDb(p.join(tempRoot.path, 'legacy.db'));
    addTearDown(a.close);
    await a.execute('DROP TABLE tb_groups');
    await expectLater(SqliteSnapshotCodec.extractRawSnapshot(a),
        throwsA(isA<DatabaseException>()));
    await a.execute('PRAGMA user_version=6');
    expect((await SqliteSnapshotCodec.extractRawSnapshot(a)).groups, isEmpty);
    await a.execute('DROP TABLE tb_notes');
    await expectLater(SqliteSnapshotCodec.extractRawSnapshot(a),
        throwsA(isA<DatabaseException>()));
  });

  for (final choice in ['keep', 'delete', 'explicit']) {
    test('legacy deletion review $choice with cached peers and retry',
        () async {
      final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
      final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
      addTearDown(() async {
        await a.close();
        await b.close();
        await ma.close();
        await mb.close();
      });
      for (final j in [1, 2, 3]) {
        final i = await _insertBookRow(a,
            title: 'Audit$j', filePath: 'file/demo$j.epub', md5: 'book$j');
        await a.insert('tb_notes', {
          'book_id': i,
          'cfi': 'cfi$j',
          'content': 'quote',
          'chapter': 'Ch 1',
          'type': 'highlight',
          'color': 'FFFF00',
          'reader_note': 'text',
          'create_time': '2026-01-01T10:00:00',
          'update_time': '2026-01-01T10:00:00'
        });
      }
      expect((await pass(a, ma)).success, true);
      expect((await pass(b, mb)).success, true);
      expect((await pass(a, ma)).success, true);
      await a.update('tb_books', {'is_deleted': 1});
      await a.delete('tb_notes');
      expect((await pass(a, ma)).success, true);
      final dir = 'anx/sync_v2/devices/${await ma.getOrCreateDeviceId()}';
      if (choice != 'explicit') {
        final json = jsonDecode(utf8.decode(server.files['$dir/state.json']!));
        for (final item in (json['books'] as Map).values) {
          item.remove('explicitDelete');
        }
        for (final item in (json['notes'] as Map).values) {
          item.remove('thoughtVersions');
        }
        final hash = DeviceStateSnapshot.fromJson(json).computeSemanticHash();
        server.files['$dir/state.json'] =
            Uint8List.fromList(utf8.encode(jsonEncode(json)));
        final manifest =
            jsonDecode(utf8.decode(server.files['$dir/manifest.json']!));
        manifest['stateHash'] = hash;
        server.files['$dir/manifest.json'] =
            Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
        final result = await pass(b, mb);
        expect(
            result.report.errors[SyncV2Module.library], SyncFailure.conflict);
        expect(result.remoteStateUploaded, false);
        expect(await b.query('tb_books', where: 'is_deleted=0'), hasLength(3));
        expect(await b.query('tb_notes'), hasLength(3));
        final review = (await DeletionReview.load(mb))!;
        expect(review.titles, hasLength(3));
        expect(review.notes, 3);
        await review.choose(mb, keep: false);
        await b.update('tb_books', {'title': 'new title'}, where: 'id=1');
        expect((await pass(b, mb)).success, false,
            reason: 'choices expire on change');
        final changed = (await DeletionReview.load(mb))!;
        expect(changed.digest, isNot(review.digest));
        await changed.choose(mb, keep: choice == 'keep');
      }
      expect((await pass(b, mb)).success, true);
      expect(await DeletionReview.load(mb), isNull);
      final count = choice == 'keep' ? 3 : 0;
      expect(
          await b.query('tb_books', where: 'is_deleted=0'), hasLength(count));
      expect(await b.query('tb_notes'), hasLength(count));
      expect((await pass(a, ma)).success, true);
      expect(
          await a.query('tb_books', where: 'is_deleted=0'), hasLength(count));
      expect(await a.query('tb_notes'), hasLength(count));
    });
  }

  test('restore comparison is read only and failure preserves live data',
      () async {
    final live = p.join(tempRoot.path, 'live.db');
    final src = p.join(tempRoot.path, 'backup.db');
    var a = await _openTempAnxDb(live);
    final b = await _openTempAnxDb(src);
    await _insertBookRow(a,
        title: 'Local', filePath: 'file/local.epub', md5: 'a');
    await _insertBookRow(b,
        title: 'Backup', filePath: 'file/back.epub', md5: 'b');
    await b.close();
    final bytes = File(src).readAsBytesSync();
    final diff = await DatabaseSyncManager.compareBackup(a, src);
    expect(diff.localOnly, ['Local']);
    expect(diff.backupOnly, ['Backup']);
    expect(File(src).readAsBytesSync(), bytes);
    for (final fault in ['close', 'wal', 'reopen', 'validate']) {
      var opens = 0;
      final r = await DatabaseSyncManager.replaceDatabaseSafely(
          sourceDbPath: src,
          localDbPath: live,
          closeDatabase: () async {
            if (fault == 'close') throw StateError('injected');
            await a.close();
            if (fault == 'wal') File('$live-wal').writeAsStringSync('pending');
          },
          openDatabaseFn: () async {
            if (fault == 'wal') {
              expect(File('$live-wal').readAsStringSync(), 'pending');
              File('$live-wal').deleteSync();
            }
            a = await _openTempAnxDb(live);
            if (fault == 'reopen' && opens++ == 0) throw StateError('injected');
          },
          validateFn: (path) async => fault == 'validate' && path == live
              ? DatabaseValidationResult.invalid('injected')
              : DatabaseValidationResult.valid());
      expect(r.isSuccess, false, reason: fault);
      expect((await a.query('tb_books')).single['title'], 'Local',
          reason: fault);
      expect(File(src).readAsBytesSync(), bytes);
    }
    await a.close();
  });

  test('legacy cover repair isolates fast, failed and delayed metadata jobs',
      () async {
    Directory(p.join(testDocumentsPathOverride!, 'databases'))
        .createSync(recursive: true);
    final d = await DBHelper().initDB();
    final file = File(p.join(documentPath, 'file', 'sample.epub'))
      ..createSync(recursive: true)
      ..writeAsStringSync('original');
    Directory(p.join(documentPath, 'cover')).createSync();
    final id = await _insertBookRow(d,
        title: 'Original title',
        filePath: 'file/sample.epub',
        md5: 'sample',
        percentage: .6);
    final book = Book.fromDb((await d.query('tb_books')).single);
    for (final delay in [-1, 0, 15]) {
      late _CoverView view;
      final job = getBookMetadata(file,
          book: book, wrapForTest: (real) => view = _CoverView(real, delay));
      if (delay < 0) {
        await expectLater(job, throwsFormatException);
      } else {
        await job;
      }
      expect(view.closed, true);
      expect(file.readAsStringSync(), 'original');
      final row = (await d.query('tb_books')).single;
      expect(row['id'], id);
      expect(row['file_path'], 'file/sample.epub');
      expect(row['reading_percentage'], .6);
      expect(row['title'], 'Original title');
      if (delay >= 0) expect(row['cover_path'], startsWith('cover/repair-'));
    }
  });

  for (final enabled in [true, false]) {
    for (final legacy in [false, true]) {
      test('reading bridge=$enabled legacy=$legacy', () async {
        final totals = <int>[];
        for (final name in [
          'A',
          'B',
          'A',
          'B',
          'A',
          'B',
          'A',
          'B',
          'A',
          'B',
          'A',
          'B'
        ]) {
          await DBHelper.close();
          testDocumentsPathOverride = p.join(tempRoot.path, name);
          Directory(p.join(testDocumentsPathOverride!, 'databases'))
              .createSync(recursive: true);
          documentPath = testDocumentsPathOverride!;
          final db = await DBHelper().initDB();
          final meta = SyncMetaStore(
            dbPathOverride: p.join(tempRoot.path, '$name-meta.db'),
          );
          final i = totals.length;
          if (i == 0) {
            await _insertBookRow(
              db,
              title: 'Audit',
              filePath: 'file/demo.epub',
              md5: 'book1',
            );
          }
          if (name == 'A' && i == (legacy ? 0 : 2)) {
            await db.insert('tb_reading_time', {
              'book_id': 1,
              'date': '2026-12-10',
              'reading_time': 100,
            });
          }
          if (i == 7) {
            await db.rawUpdate(
                'UPDATE tb_reading_time SET reading_time=reading_time+30');
          }
          if (i == 9 && enabled) {
            final path = p.join(tempRoot.path, 'external.db');
            final remote = CalibreDbBridge.remoteDbPath;
            await File(path).writeAsBytes(server.files[remote]!);
            final other = await _openTempAnxDb(path);
            await other.rawUpdate(
                'UPDATE tb_reading_time SET reading_time=reading_time+20');
            await other.close();
            await server.writeBytesAtomic(
                remote, await File(path).readAsBytes());
            await db.rawUpdate(
                'UPDATE tb_reading_time SET reading_time=reading_time+10');
          }
          final result = await SyncV2Engine(metaStore: meta).runMetadataSync(
            client: server,
            localDb: db,
            options: SyncV2Options(
              enableCalibreBridge: enabled,
              computeMissingMd5: false,
            ),
          );
          expect(result.success, true, reason: result.errorMessage);
          totals.add(
            (await db.rawQuery(
              'select coalesce(sum(reading_time),0) as s from tb_reading_time',
            ))
                .single['s'] as int,
          );
          await meta.close();
        }
        expect(totals, [
          legacy ? 100 : 0,
          legacy ? 100 : 0,
          100,
          100,
          100,
          100,
          100,
          130,
          130,
          ...List.filled(3, enabled ? 160 : 130)
        ]);
      });
    }
  }
  for (final edit in ['Hello', 'Rewrite', '']) {
    test('ordinary note $edit', () async {
      final a = await _openTempAnxDb(p.join(tempRoot.path, 'a.db'));
      final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
      final ma = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'ma.db'),
      );
      final mb = SyncMetaStore(
        dbPathOverride: p.join(tempRoot.path, 'mb.db'),
      );
      addTearDown(() async {
        await a.close();
        await b.close();
        await ma.close();
        await mb.close();
      });
      final i = await _insertBookRow(
        a,
        title: 'Audit',
        filePath: 'file/demo.epub',
        md5: 'book1',
      );
      await a.insert('tb_notes', {
        'book_id': i,
        'content': 'A quote',
        'cfi': 'cfi_a',
        'chapter': 'Ch 1',
        'type': 'highlight',
        'color': 'FFFF00',
        'reader_note': 'Hello world',
        'create_time': '2026-01-01T10:00:00',
        'update_time': '2026-01-01T10:00:00',
      });
      Future<String> pass(Database d, SyncMetaStore m) async {
        final r = await SyncV2Engine(metaStore: m).runMetadataSync(
          client: server,
          localDb: d,
          options: const SyncV2Options(
            enableCalibreBridge: false,
            computeMissingMd5: false,
          ),
        );
        expect(r.success, true, reason: r.errorMessage);
        return (await d.query('tb_notes')).firstOrNull?['reader_note']
                as String? ??
            '';
      }

      expect(await pass(a, ma), 'Hello world');
      expect(await pass(b, mb), 'Hello world');
      await b.update('tb_notes', {
        'reader_note': edit,
        'update_time': DateTime.now().toIso8601String(),
      });
      final out = [await pass(b, mb), await pass(a, ma), await pass(b, mb)];
      expect(out, [edit, edit, edit]);
      expect(await ThoughtConflicts.list(a), isEmpty);
      // A real concurrent edit and delete must not be resolved by the clock.
      await a.update('tb_notes', {'reader_note': 'second draft'});
      await b.delete('tb_notes');
      await pass(a, ma);
      await pass(b, mb);
      await pass(a, ma);
      final review = (await ThoughtConflicts.list(a)).single;
      expect(review.versions.heads.values.toSet(), {'second draft', null});
      await ThoughtConflicts.resolve(a, review, 'second draft');
      expect(await pass(a, ma), 'second draft');
      expect(await pass(b, mb), 'second draft');
      expect(await ThoughtConflicts.list(b), isEmpty);
    });
  }
  test('dirty paths', () async {
    await DBHelper.close();
    Directory(p.join(testDocumentsPathOverride!, 'databases'))
        .createSync(recursive: true);
    final db = await DBHelper().initDB();
    final i = await _insertBookRow(
      db,
      title: 'Audit',
      filePath: 'file/demo.epub',
      md5: 'book1',
    );
    final dirty = SyncDirtyTracker.instance;
    dirty.resetForTesting();
    await ReadingTimeDao().insertReadingSession(bookId: i, readingTime: 100);
    expect(dirty.hasUnsyncedChanges, isTrue, reason: 'reading time');
    dirty.resetForTesting();
    final tid = await TagDao().insertTag('test');
    expect(dirty.hasUnsyncedChanges, isTrue, reason: 'create tag');
    dirty.resetForTesting();
    await TagDao().updateTag(tid, newName: 'renamed');
    expect(dirty.hasUnsyncedChanges, isTrue, reason: 'rename tag control');
    dirty.resetForTesting();
    await container.read(groupDaoProvider.future);
    await container.read(groupDaoProvider.notifier).insertGroup(6);
    expect(dirty.hasUnsyncedChanges, isTrue, reason: 'create group');
    dirty.resetForTesting();
    await container.read(bookmarkProvider(i).future);
    final model = BookmarkModel(
      bookId: i,
      content: 'sample',
      cfi: 'cfi_a',
      chapter: 'One',
      percentage: 0.1,
      createTime: DateTime.now(),
      updateTime: DateTime.now(),
    );
    await container.read(bookmarkProvider(i).notifier).addBookmark(model);
    expect(dirty.hasUnsyncedChanges, isTrue, reason: 'add bookmark');
    await db.insert('tb_notes', {
      'book_id': i,
      'content': 'A quote',
      'cfi': 'cfi_b',
      'chapter': 'Ch 1',
      'type': 'highlight',
      'color': 'FFFF00',
      'reader_note': 'hello',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00',
    });
    await container
        .read(bookmarkProvider(i).notifier)
        .addBookmark(model.copyWith(cfi: 'cfi_b'));
    expect(
        (await db.query('tb_notes', where: "type='bookmark'"))
            .map((e) => e['cfi']),
        unorderedEquals(['cfi_a', 'cfi_b']));
  });
  test('restore on fresh device must not count synced time again', () async {
    final path = p.join(tempRoot.path, 'original.db');
    final copy = p.join(tempRoot.path, 'restored.db');
    final a = await _openTempAnxDb(path);
    final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
    final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
    addTearDown(ma.close);
    addTearDown(mb.close);
    final book = await _insertBookRow(a,
        title: 'One', filePath: 'file/demo.epub', md5: 'one');
    expect((await pass(a, ma)).success, true);
    await a.insert('tb_reading_time',
        {'book_id': book, 'date': '2026-12-10', 'reading_time': 100});
    expect((await pass(a, ma)).success, true);
    await a.close();
    await File(path).copy(copy);
    await mb.setKv('library_restored', '1');
    final b = await _openTempAnxDb(copy);
    addTearDown(b.close);
    for (final expected in [100, 130, 130]) {
      expect((await pass(b, mb)).success, true);
      expect(
          (await b.query('tb_reading_time')).single['reading_time'], expected);
      if (expected == 100)
        await b.rawUpdate(
            'UPDATE tb_reading_time SET reading_time=reading_time+30');
    }
    expect(
        await ma.getOrCreateDeviceId(), isNot(await mb.getOrCreateDeviceId()));
  });

  test('complete backup from the worker restores books without device identity',
      () async {
    Directory(p.join(documentPath, 'databases')).createSync(recursive: true);
    final db = await DBHelper().initDB();
    await _insertBookRow(db,
        title: 'Title', filePath: 'file/demo.epub', md5: 'book');
    File(p.join(documentPath, 'file', 'demo.epub'))
      ..createSync(recursive: true)
      ..writeAsStringSync('demo');
    final meta = SyncMetaStore();
    final deviceId = await meta.getOrCreateDeviceId();
    await meta.close();
    final job = await tempRoot.createTemp('pack-');
    final zip = await createLibraryBackup(job);
    final extracted = await tempRoot.createTemp('extract-');
    await extractZipSafely(zipFilePath: zip, destinationPath: extracted.path);
    expect(File(p.join(extracted.path, 'anx_shared_prefs.json')).existsSync(),
        true);
    expect(
        Directory(p.join(extracted.path, 'databases'))
            .listSync()
            .where((e) => p.basename(e.path).startsWith('sync_meta.db')),
        isEmpty);
    final target = await tempRoot.createTemp('restore-');
    final dst = Directory(p.join(target.path, 'databases'));
    await BackupRestoreService.restoreFromExtractedDir(
        extractedDir: extracted,
        documentsDir: target,
        databasesDir: dst,
        closeDatabase: () async {},
        openAndVerifyDatabase: () async {
          final copy =
              await _openTempAnxDb(p.join(dst.path, 'app_database.db'));
          try {
            expect((await copy.query('tb_books')).single['title'], 'Title');
          } finally {
            await copy.close();
          }
        });
    expect(File(p.join(target.path, 'file', 'demo.epub')).readAsStringSync(),
        'demo');
    final fresh =
        SyncMetaStore(dbPathOverride: p.join(dst.path, 'sync_meta.db'));
    expect(await fresh.getOrCreateDeviceId(), isNot(deviceId));
    await fresh.close();
    expect((await db.query('tb_books')).single['title'], 'Title');
  });

  test(
      'backup paths stay on the destination device even with older preferences',
      () async {
    final prefs = Prefs();
    prefs.customStoragePath = 'destination';
    expect(await prefs.buildPrefsBackupMap(),
        isNot(contains('customStoragePath')));
    await prefs.applyPrefsBackupMap({
      'customStoragePath': {'type': 'string', 'value': 'source'}
    });
    expect(prefs.customStoragePath, 'destination');
  });

  test('backup identity and pending WAL', () async {
    final source = Directory(p.join(tempRoot.path, 'extracted', 'databases'))
      ..createSync(recursive: true);
    final target = Directory(p.join(tempRoot.path, 'to', 'databases'))
      ..createSync(recursive: true);
    Future<String> create(Directory dir, String title) async {
      final db = await _openTempAnxDb(p.join(dir.path, 'app_database.db'));
      await _insertBookRow(
        db,
        title: title,
        filePath: 'file/sample.epub',
        md5: 't',
      );
      await db.close();
      final meta = SyncMetaStore(
        dbPathOverride: p.join(dir.path, 'sync_meta.db'),
      );
      final id = await meta.getOrCreateDeviceId();
      await meta.close();
      return id;
    }

    final first = await create(source, 'A'), second = await create(target, 'B');
    expect(first, isNot(second));
    final dbPath = p.join(source.path, 'app_database.db');
    final db = native.sqlite3.open(dbPath);
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA wal_autocheckpoint=0');
    db.execute("UPDATE tb_books SET title='Latest'");
    final archivedDb = File(dbPath).readAsBytesSync();
    final pending = File('$dbPath-wal').readAsBytesSync();
    db.dispose();
    File(dbPath).writeAsBytesSync(archivedDb);
    File('$dbPath-wal').writeAsBytesSync(pending);
    await BackupRestoreService.restoreFromExtractedDir(
      extractedDir: source.parent,
      documentsDir: target.parent,
      databasesDir: target,
      closeDatabase: () async {},
      openAndVerifyDatabase: () async {
        final db = await _openTempAnxDb(
          p.join(target.path, 'app_database.db'),
        );
        expect((await db.query('tb_books')).single['title'], 'Latest');
        await db.close();
      },
    );
    final meta = SyncMetaStore(
      dbPathOverride: p.join(target.path, 'sync_meta.db'),
    );
    final restored = await meta.getOrCreateDeviceId();
    await meta.close();
    expect(restored, second);
  });
  test('older local restoration and cached peer', () async {
    final live = p.join(tempRoot.path, 'a.db');
    final src = p.join(tempRoot.path, 'old.db');
    var a = await _openTempAnxDb(live);
    final b = await _openTempAnxDb(p.join(tempRoot.path, 'b.db'));
    final ma = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'ma.db'));
    final mb = SyncMetaStore(dbPathOverride: p.join(tempRoot.path, 'mb.db'));
    addTearDown(() async {
      await a.close();
      await b.close();
      await ma.close();
      await mb.close();
    });
    Future<void> sync(Database d, SyncMetaStore m) async {
      final r = await SyncV2Engine(metaStore: m).runMetadataSync(
        client: server,
        localDb: d,
        options: const SyncV2Options(
          enableCalibreBridge: false,
          computeMissingMd5: false,
        ),
      );
      expect(r.success, true, reason: r.errorMessage);
    }

    await _insertBookRow(
      a,
      title: 'Early',
      filePath: 'file/early.epub',
      md5: 'early',
    );
    await sync(a, ma);
    await a.close();
    await File(live).copy(src);
    a = await _openTempAnxDb(live);
    await _insertBookRow(
      a,
      title: 'New',
      filePath: 'file/new.epub',
      md5: 'new',
    );
    await a.insert('tb_notes', {
      'book_id': 1,
      'cfi': 'note',
      'content': 'quote',
      'chapter': 'Ch 1',
      'type': 'highlight',
      'color': 'FFFF00',
      'reader_note': 'new note',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00'
    });
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    Future<List<Object?>> active(Database d) async => (await d.query(
          'tb_books',
          where: 'is_deleted=0',
        ))
            .map((e) => e['title'])
            .toList();
    expect(await active(b), unorderedEquals(['Early', 'New']));
    await ma.setKv('library_restored', '1');
    final r = await DatabaseSyncManager.replaceDatabaseSafely(
      sourceDbPath: src,
      localDbPath: live,
      requireNonEmptyBooks: false,
      closeDatabase: () async => a.close(),
      openDatabaseFn: () async {
        a = await _openTempAnxDb(live);
      },
    );
    expect(r.isSuccess, true, reason: r.message);
    await sync(a, ma);
    await sync(b, mb);
    expect(await a.query('tb_notes'), hasLength(1));
    expect(await b.query('tb_notes'), hasLength(1));
    expect(await active(a), unorderedEquals(['Early', 'New']));
    expect(await active(b), unorderedEquals(['Early', 'New']));
  });
  for (final bridge in [true, false]) {
    for (final mode in ['control', 'short-lock', 'injected', 'sqlite-lock']) {
      test('query exception $mode bridge=$bridge', () async {
        Future<Database> switchTo(String name) async {
          await DBHelper.close();
          testDocumentsPathOverride = p.join(tempRoot.path, name);
          Directory(p.join(testDocumentsPathOverride!, 'databases'))
              .createSync(recursive: true);
          documentPath = testDocumentsPathOverride!;
          return DBHelper().initDB();
        }

        var a = await switchTo('A');
        final ma = SyncMetaStore(
          dbPathOverride: p.join(tempRoot.path, 'ma.db'),
        );
        final mb = SyncMetaStore(
          dbPathOverride: p.join(tempRoot.path, 'mb.db'),
        );
        addTearDown(() async {
          await DBHelper.close();
          await ma.close();
          await mb.close();
        });
        for (final j in [1, 2, 3]) {
          final i = await _insertBookRow(
            a,
            title: 'Audit$j',
            filePath: 'file/demo$j.epub',
            md5: 'book$j',
          );
          await a.insert('tb_notes', {
            'book_id': i,
            'content': 'A quote',
            'cfi': 'cfi_a',
            'chapter': 'Ch 1',
            'type': 'highlight',
            'color': 'FFFF00',
            'reader_note': 'hello',
            'create_time': '2026-01-01T10:00:00',
            'update_time': '2026-01-01T10:00:00',
          });
        }
        Future<SyncV2RunResult> pass(Database d, SyncMetaStore m) =>
            SyncV2Engine(metaStore: m).runMetadataSync(
              client: server,
              localDb: d,
              options: SyncV2Options(
                enableCalibreBridge: bridge,
                computeMissingMd5: false,
              ),
            );
        expect((await pass(a, ma)).success, true);
        var b = await switchTo('B');
        expect((await pass(b, mb)).success, true);
        expect((await b.query('tb_books', where: 'is_deleted=0')).length, 3);
        final sid = await ma.getOrCreateDeviceId();
        a = await switchTo('A');
        await a.rawQuery('PRAGMA journal_mode = DELETE');
        await a.rawQuery(mode == 'short-lock'
            ? 'PRAGMA busy_timeout = 3000'
            : 'PRAGMA busy_timeout = 80');
        final path = 'anx/sync_v2/devices/$sid/state.json';
        final previous = server.files[path]!;
        final r = await pass(_Fault(a, mode), ma);
        if (mode == 'control' || mode == 'short-lock') {
          expect(r.success, true);
        } else {
          expect(r.success, false);
          expect(r.remoteStateUploaded, false);
          expect(server.files[path], previous);
        }
        b = await switchTo('B');
        expect((await pass(b, mb)).success, true);
        expect(await b.query('tb_books', where: 'is_deleted=0'), hasLength(3));
        expect(await b.query('tb_notes'), hasLength(3));
        a = await switchTo('A');
        expect((await pass(a, ma)).success, true);
        expect(await a.query('tb_notes'), hasLength(3));
        if (mode == 'control') {
          await a.update('tb_books', {'is_deleted': 1}, where: 'id=1');
          expect((await pass(a, ma)).success, true);
          b = await switchTo('B');
          final afterDelete = await pass(b, mb);
          expect(afterDelete.success, true, reason: afterDelete.errorMessage);
          expect(
              await b.query('tb_books', where: 'is_deleted=0'), hasLength(2));
          expect(await DeletionReview.load(mb), isNull);
        }
      });
    }
  }
}

class _Fault implements Database {
  _Fault(this.db, this.mode);
  final String mode;
  final Database db;
  bool thrown = false;
  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction) action, {
    bool? exclusive,
  }) =>
      db.transaction(action, exclusive: exclusive);
  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    Future<List<Map<String, Object?>>> read() => db.query(
          table,
          distinct: distinct,
          columns: columns,
          where: where,
          whereArgs: whereArgs,
          groupBy: groupBy,
          having: having,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
        );
    if (table != 'tb_books' || thrown || mode == 'control') return read();
    thrown = true;
    if (mode == 'injected') throw StateError('injected read fault');
    final other = native.sqlite3.open(db.path);
    try {
      other.execute('BEGIN EXCLUSIVE');
      if (mode == 'short-lock') {
        final pending = read();
        await Future<void>.delayed(const Duration(milliseconds: 35));
        other.execute('ROLLBACK');
        return await pending;
      }
      try {
        return await read();
      } finally {
        other.execute('ROLLBACK');
      }
    } finally {
      other.dispose();
    }
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _CoverView implements AnxHeadlessWebView, EpubWebViewController {
  _CoverView(this.real, this.delay);
  final AnxHeadlessWebView real;
  final int delay;
  bool closed = false;
  @override
  Future<void> run() async {
    if (delay < 0) {
      real.onLoadError!(this, null, 500, 'bad');
      return;
    }
    real.onLoadStop!(this, null);
  }

  @override
  void addJavaScriptHandler(
      {required String handlerName, required EpubJavaScriptHandler callback}) {
    void send() => callback([
          {
            'cover': 'data:image/png;base64,ZmFrZQ==',
            'title': 'Not a replacement'
          }
        ]);
    if (delay > 0) {
      Future.delayed(Duration(milliseconds: delay), send);
    } else {
      send();
    }
  }

  @override
  Future<void> dispose() async {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
