part of 'sync_v2_and_font_fix_test.dart';

void _replacementCases(Directory Function() root,
    _FakeSyncV2WebdavClient Function() client, ProviderContainer container) {
  test('Foliate validation cannot import a second row or overwrite metadata',
      () async {
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    await _insertBookRow(db, title: '旧书', filePath: 'file/old.mobi');
    final bytes = Uint8List(350)
      ..setAll(60, 'BOOKMOBI'.codeUnits)
      ..setAll(104, 'MOBI'.codeUnits);
    ByteData.sublistView(bytes)
      ..setUint16(76, 1)
      ..setUint32(78, 88)
      ..setUint16(88, 2);
    final picked =
        await File(p.join(root().path, 'picked.mobi')).writeAsBytes(bytes);
    for (final delay in [-1, 0]) {
      late _CoverView view;
      final result = getBookMetadata(picked,
          validateOnly: true,
          wrapForTest: (real) => view = _CoverView(real, delay));
      if (delay < 0) {
        await expectLater(result, throwsFormatException);
      } else {
        await result;
      }
      expect(view.closed, isTrue);
      final row = (await db.query('tb_books')).single;
      expect(row['title'], '旧书');
      expect(row['file_path'], 'file/old.mobi');
      expect(row['cover_path'], 'cover/c.png');
      expect(await picked.readAsBytes(), bytes);
    }
  });

  test(
      'replacement protects a standalone upload, download or release across accounts',
      () async {
    final server = client();
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    await initBasePath();
    Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    Prefs().saveWebdavStatus(true);
    SyncClientFactory.setClientForTesting(server);
    final sync = container.read(syncProvider.notifier);
    sync.resetSyncCoordinationForTesting();
    container.invalidate(syncStatusProvider);
    addTearDown(() async {
      await container.read(syncStatusProvider.future);
      container.invalidate(syncStatusProvider);
    });
    Future<Book> sample(String name) async {
      final id = await _insertBookRow(db,
          title: name, filePath: 'file/$name.epub', coverPath: '');
      return bookDao.selectBookById(id);
    }

    final upload = await sample('upload');
    final download = await sample('download');
    final release = await sample('release');
    final local = await sample('local');
    await File(upload.fileFullPath).writeAsBytes([1, 2]);
    for (final book in [download, release]) {
      await server.writeBytes(
          'anx/data/${book.filePath}', Uint8List.fromList([3, 4, 5]));
    }
    await File(release.fileFullPath).writeAsBytes([3, 4, 5]);
    expect(await keepBookOnReplacement(upload), isFalse);
    await sync.syncFiles();
    expect(await sync.downloadBook(download), isTrue);
    await sync.releaseBook(release);
    expect(await File(release.fileFullPath).exists(), isFalse);
    expect(sync.busyWithLibrary, isFalse);
    final otherScope = SyncMetaStore(accountScope: 'another-account');
    addTearDown(otherScope.close);
    for (final book in [upload, download, release]) {
      expect(await keepBookOnReplacement(book, metaStore: otherScope), isTrue,
          reason: book.title);
    }
    expect(await keepBookOnReplacement(local, metaStore: otherScope), isFalse);
  });

  test(
      'replacement recognizes a legacy database upload without an original file',
      () async {
    final server = client();
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    await initBasePath();
    Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    Prefs().saveWebdavStatus(true);
    SyncClientFactory.setClientForTesting(server);
    final sync = container.read(syncProvider.notifier);
    sync.resetSyncCoordinationForTesting();
    final id = await _insertBookRow(db,
        title: '旧书', filePath: 'file/story.epub', md5: 'legacy');
    final published = await bookDao.selectBookById(id);
    expect(await keepBookOnReplacement(published), isFalse);
    expect(await sync.syncDatabase(SyncDirection.upload), isTrue);
    expect(server.files, contains('anx/database7.db'));
    expect(await keepBookOnReplacement(published), isTrue);
    final laterId = await _insertBookRow(db,
        title: '新书', filePath: 'file/new.epub', md5: 'local-only');
    expect(await keepBookOnReplacement(await bookDao.selectBookById(laterId)),
        isFalse);
  });

  test('replacement after a failed first PUT stays local on retry', () async {
    final server = client();
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    final meta = SyncMetaStore(accountScope: 'A');
    addTearDown(meta.close);
    final engine = SyncV2Engine(metaStore: meta);
    Future<SyncV2RunResult> run() => engine.runMetadataSync(
        client: server,
        localDb: db,
        options: const SyncV2Options(
            enableCalibreBridge: false, computeMissingMd5: false));
    final input =
        await File(p.join(root().path, 'old.txt')).writeAsString('旧版');
    await getFileDir().create();
    final old =
        await (await convertFromTxt(input)).copy(getBasePath('file/old.epub'));
    final digest = md5.convert(await old.readAsBytes()).toString();
    final id = await _insertBookRow(db,
        title: '旧书', filePath: 'file/old.epub', md5: digest);
    final book = await bookDao.selectBookById(id);
    server.failWrites.add('/state.json');
    expect((await run()).success, isFalse);
    expect((await meta.loadEntityMeta('book')).keys, contains('md5:$digest'));
    expect(await keepBookOnReplacement(book), isFalse);
    final next = await File(p.join(root().path, 'new.txt')).writeAsString('新版');
    expect(await replaceBookFile(book, next, 'txt', keepOriginal: false), id);
    expect(await old.exists(), isFalse);
    server.failWrites.clear();
    expect((await run()).success, isTrue);
    final current = await bookDao.selectBookById(id);
    expect(await keepBookOnReplacement(current), isTrue);
    expect((await meta.loadEntityMeta('book')).keys, ['md5:${current.md5}']);
    expect(await db.query('tb_books'), hasLength(1));
    await meta.resetSyncState();
    expect(await keepBookOnReplacement(current), isTrue);
  });

  test('replacement upgrades legacy published keys across accounts', () async {
    final path = p.join(root().path, 'legacy-meta.db');
    final store = SyncMetaStore(dbPathOverride: path);
    await store.setKv('v2_last_uploaded_state_hash', 'legacy');
    await store.close();
    final sqlite = native.sqlite3.open(path);
    sqlite.execute('DROP TABLE shared_books');
    sqlite.execute(
        "INSERT INTO entity_meta VALUES ('book','path:old.epub','{}')");
    sqlite.dispose();
    final upgraded = SyncMetaStore(dbPathOverride: path, accountScope: 'other');
    addTearDown(upgraded.close);
    expect(await upgraded.wasBookShared('later-md5', r'file\old.epub'), isTrue);
    expect(await upgraded.wasBookShared('new-md5', 'file/new.epub'), isFalse);
  });

  test(
      'two cached libraries keep notes and compatible progress across an interrupted replacement sync',
      () async {
    final server = client();
    await Directory(p.join(documentPath, 'databases')).create();
    final a = await DBHelper().initDB();
    final b = await _openTempAnxDb(p.join(root().path, 'b.db'));
    final ma = SyncMetaStore(dbPathOverride: p.join(root().path, 'ma.db'));
    final mb = SyncMetaStore(dbPathOverride: p.join(root().path, 'mb.db'));
    addTearDown(b.close);
    addTearDown(ma.close);
    addTearDown(mb.close);
    Future<void> sync(Database db, {bool offline = false}) async {
      server.offline = offline;
      final result =
          await SyncV2Engine(metaStore: db == a ? ma : mb).runMetadataSync(
        client: server,
        localDb: db,
        options: const SyncV2Options(
            enableCalibreBridge: false, computeMissingMd5: false),
      );
      expect(result.success, !offline, reason: result.errorMessage);
    }

    const position = 'epubcfi(/6/2!/4/2/1:2)';
    final source = File(p.join(root().path, 'old.txt'));
    await source.writeAsString('第一章\n码头有一盏红灯');
    final original = await convertFromTxt(source);
    final oldDigest = md5.convert(await original.readAsBytes()).toString();
    await getFileDir().create();
    await original.copy(getBasePath('file/old.epub'));
    await server.uploadFile(original.path, 'anx/data/file/old.epub');
    final oldCopy = File(p.join(root().path, 'peer', 'file', 'old.epub'));
    await server.downloadFile('anx/data/file/old.epub', oldCopy.path);
    final id = await _insertBookRow(a,
        title: '修订版',
        filePath: 'file/old.epub',
        md5: oldDigest,
        position: position,
        percentage: .53);
    Future<void> note(Database db, int bookId, String cfi, String text) async {
      await db.insert('tb_notes', {
        'book_id': bookId,
        'type': 'highlight',
        'content': '旧版划线',
        'cfi': cfi,
        'reader_note': text,
        'chapter': '第一章',
        'color': 'ABCDE0',
        'create_time': '2026-01-01T10:00:00',
        'update_time': '2026-01-01T10:00:00',
      });
    }

    await note(a, id, position, '同步过的笔记');
    for (final db in [a, b, a, b]) {
      await sync(db);
    }
    for (final meta in [ma, mb]) {
      expect((await meta.loadRemoteDevices()).values.single.cachedStateJson,
          isNotNull);
    }

    final otherId = (await b.query('tb_books')).single['id'] as int;
    await note(b, otherId, 'epubcfi(/6/2!/4/2/1:6)', '乙离线记下的旧版想法');
    final input = await File(p.join(root().path, 'new.txt'))
        .writeAsString('第一章\n山顶有一座白塔');
    final nextEpub = await convertFromTxt(input);
    final old = await bookDao.selectBookById(id);
    expect(await keepBookOnReplacement(old, metaStore: ma), isTrue);
    final newId = await replaceBookFile(old, nextEpub, 'epub',
        keepOriginal: true,
        editionTitle: (title) => '$title（新版）',
        metaStore: ma);
    expect(newId, isNot(id));
    final revised = await bookDao.selectBookById(newId);
    expect(revised.title, '修订版（新版）');
    expect((await bookDao.selectBookById(id)).toMap(), old.toMap());
    expect(md5.convert(await File(old.fileFullPath).readAsBytes()).toString(),
        oldDigest);
    expect(await a.query('tb_books'), hasLength(2));
    expect(revised.md5, isNot(oldDigest));
    await sync(a, offline: true);
    server.offline = false;
    await server.uploadFile(
        revised.fileFullPath, 'anx/data/${revised.filePath}',
        ifNoneMatchAny: true);
    for (final db in [a, b, a, b, a]) {
      await sync(db);
    }
    for (final db in [a, b]) {
      expect(await db.query('tb_books'), hasLength(2));
      final rows = await db.rawQuery('''
        SELECT b.file_md5, b.last_read_position, b.reading_percentage, n.reader_note
        FROM tb_books b JOIN tb_notes n ON n.book_id=b.id
        WHERE b.is_deleted=0
      ''');
      final current =
          rows.where((row) => row['file_md5'] == revised.md5).single;
      expect(current['reader_note'], '同步过的笔记');
      expect(current['last_read_position'], position);
      expect(current['reading_percentage'], .53);
      final previous = rows.where((row) => row['file_md5'] == oldDigest);
      expect(previous.map((r) => r['reader_note']),
          unorderedEquals(['同步过的笔记', '乙离线记下的旧版想法']));
    }
    final second = Book.fromDb((await b
            .query('tb_books', where: 'file_md5 = ?', whereArgs: [revised.md5]))
        .single);
    final newCopy = File(p.join(root().path, 'peer', second.filePath));
    await server.downloadFile('anx/data/${second.filePath}', newCopy.path);
    expect(md5.convert(await newCopy.readAsBytes()).toString(), revised.md5);
    expect(md5.convert(await oldCopy.readAsBytes()).toString(), oldDigest);
    final oldText = (await extractEpub(oldCopy.path)).map((p) => p.text).join();
    final newText = (await extractEpub(newCopy.path)).map((p) => p.text).join();
    expect(oldText, contains('红灯'));
    expect(newText, contains('白塔'));
    expect(newText, isNot(contains('红灯')));
  });
}
