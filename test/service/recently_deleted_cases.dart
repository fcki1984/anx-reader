part of 'sync_v2_and_font_fix_test.dart';

void _recentlyDeletedCases(
    Directory Function() root, _FakeSyncV2WebdavClient Function() client) {
  late Database a, b;
  late SyncMetaStore ma, mb;
  late DateTime time;
  late RecentlyDeleted phone, desktop;
  String digest(String text) => md5.convert(utf8.encode(text)).toString();
  File file(RecentlyDeleted bin, String path) => File(p.join(bin.root, path));
  Future<void> put(RecentlyDeleted bin, String path, String content) async {
    final original = file(bin, path);
    await original.parent.create(recursive: true);
    await original.writeAsString(content);
  }

  Future<Book> get(Database db, [int id = 1]) async => Book.fromDb(
      (await db.query('tb_books', where: 'id=?', whereArgs: [id])).single);
  Future<void> sync(Database db, SyncMetaStore meta,
      {bool fail = false}) async {
    final result = await SyncV2Engine(metaStore: meta).runMetadataSync(
        client: client(),
        localDb: db,
        options: const SyncV2Options(
            enableCalibreBridge: false, computeMissingMd5: false));
    expect(result.success, !fail, reason: result.errorMessage);
    await (db == a ? phone : desktop).reconcile();
  }

  setUp(() async {
    time = DateTime.now();
    a = await _openTempAnxDb(p.join(root().path, 'a.db'));
    b = await _openTempAnxDb(p.join(root().path, 'b.db'));
    ma = SyncMetaStore(dbPathOverride: p.join(root().path, 'ma.db'));
    mb = SyncMetaStore(dbPathOverride: p.join(root().path, 'mb.db'));
    addTearDown(a.close);
    addTearDown(b.close);
    addTearDown(ma.close);
    addTearDown(mb.close);
    await ma.setKv('device_id', 'phone');
    await mb.setKv('device_id', 'desktop');
    phone =
        RecentlyDeleted(a, root: p.join(root().path, 'phone'), now: () => time);
    desktop = RecentlyDeleted(b,
        root: p.join(root().path, 'desktop'), now: () => time);
  });

  test(
      'last book: cached peers, offline retry, restart and restore preserve progress and notes',
      () async {
    await _insertBookRow(a,
        title: 'Book',
        filePath: 'file/book.epub',
        md5: digest('edition'),
        position: 'p9',
        percentage: .32);
    await a.insert('tb_notes', {
      'book_id': 1,
      'content': 'text',
      'cfi': 'cfi-1',
      'chapter': 'chapter',
      'type': 'highlight',
      'color': '408675',
      'reader_note': 'thought',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00',
    });
    for (final bin in [phone, desktop]) {
      await put(bin, 'file/book.epub', 'edition');
      await put(bin, 'cover/c.png', 'cover');
    }
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    final original = await get(a);
    await phone.move(original);
    expect(file(phone, 'file/book.epub').existsSync(), isFalse);
    expect(file(phone, 'cover/c.png').existsSync(), isFalse);
    expect((await get(a)).updateTime, original.updateTime);
    client().offline = true;
    await sync(a, ma, fail: true);
    client().offline = false;
    time = time.add(const Duration(days: 25));
    await sync(a, ma);
    await sync(b, mb);
    await sync(b, mb);
    expect(file(desktop, 'file/book.epub').existsSync(), isFalse);
    final deleted = (await desktop.entries()).single;
    expect(deleted.daysLeft, 5);
    expect(deleted.hasOriginal, isTrue);
    await desktop.restore(deleted);
    await sync(b, mb);
    await sync(a, ma);
    for (final bin in [phone, desktop]) {
      final current = await get(bin.db);
      expect(current.isDeleted, isFalse);
      expect(current.lastReadPosition, 'p9');
      expect(current.readingPercentage, .32);
      expect((await bin.db.query('tb_notes')).single['reader_note'], 'thought');
      expect(file(bin, 'file/book.epub').readAsStringSync(), 'edition');
      expect(file(bin, 'cover/c.png').readAsStringSync(), 'cover');
      expect(await bin.entries(), isEmpty);
    }
    expect(await phone.hasEntries(), isFalse);
  });

  test(
      'repeated delete, reused name and shared cover cannot overwrite another edition',
      () async {
    await _insertBookRow(a,
        title: 'Twin', filePath: r'file\same.epub', md5: digest('one'));
    await _insertBookRow(a,
        title: 'Twin', filePath: 'file/other.epub', md5: digest('two'));
    await put(phone, 'file/same.epub', 'one');
    await put(phone, 'file/other.epub', 'two');
    await put(phone, 'cover/c.png', 'shared');
    final stale = await get(a);
    await phone.move(stale);
    await expectLater(phone.move(stale), throwsA(isA<BookDeletionChanged>()));
    expect(file(phone, 'cover/c.png').readAsStringSync(), 'shared');
    final entry = (await phone.entries()).single;
    await phone.move(await get(a, 2));
    expect(file(phone, 'cover/c.png').existsSync(), isFalse);
    await put(phone, 'file/same.epub', 'someone else');
    await phone.restore(entry);
    final first = await get(a);
    expect(file(phone, first.filePath).readAsStringSync(), 'one');
    expect(file(phone, 'file/same.epub').readAsStringSync(), 'someone else');
    await phone.restore((await phone.entries()).single);
    expect(file(phone, 'cover/c.png').readAsStringSync(), 'shared');
    time = time.add(const Duration(seconds: 1));
    await phone.move(first);
    await expectLater(
        phone.restore(entry), throwsA(isA<BookDeletionChanged>()));
    expect((await phone.entries()).single.hasOriginal, isTrue);
  });

  test(
      'missing local originals require explicit consent and can restore metadata only',
      () async {
    await _insertBookRow(a,
        title: 'Cloud CBZ',
        filePath: 'file/missing.cbz',
        md5: digest('not here'),
        position: '3/7');
    await phone.move(await get(a));
    final missing = (await phone.entries()).single;
    expect(missing.hasOriginal, isFalse);
    await expectLater(
        phone.restore(missing), throwsA(isA<BookDeletionChanged>()));
    await phone.restore(missing, allowMissing: true);
    expect((await get(a)).lastReadPosition, '3/7');
    expect((await get(a)).isDeleted, isFalse);
    expect(file(phone, 'file/missing.cbz').existsSync(), isFalse);
  });

  test(
      '30 days starts on deletion, across reopen and retries. Expiry cannot touch a later same-name file',
      () async {
    await _insertBookRow(a,
        title: 'Book', filePath: 'file/mine.cbz', md5: digest('pages'));
    await put(phone, 'file/mine.cbz', 'pages');
    await put(phone, 'cover/c.png', 'png');
    await phone.move(await get(a));
    final old = (await phone.entries()).single;
    await put(phone, 'file/mine.cbz', 'new');
    time = time.add(const Duration(days: 29, hours: 23));
    final reopened = RecentlyDeleted(a, root: phone.root, now: () => time);
    await reopened.reconcile();
    expect((await reopened.entries()).single.daysLeft, 1);
    time = time.add(const Duration(hours: 1));
    await expectLater(
        reopened.restore(old), throwsA(isA<BookDeletionChanged>()));
    await reopened.reconcile();
    await reopened.reconcile();
    expect((await get(a)).isDeleted, isTrue);
    expect(await reopened.entries(), isEmpty);
    expect(
        Directory(p.join(phone.root, '.trash', 'library')).listSync(), isEmpty);
    expect(file(phone, 'file/mine.cbz').readAsStringSync(), 'new');
  });

  test(
      'same filename without a digest requires review, keeping it leaves the other copy intact',
      () async {
    await _insertBookRow(a, title: 'Twin', filePath: 'file/twin.pdf');
    await put(phone, 'file/twin.pdf', 'first');
    await put(desktop, 'file/twin.pdf', 'second');
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    await phone.move(await get(a));
    await sync(a, ma);
    await sync(b, mb, fail: true);
    expect((await get(b)).isDeleted, isFalse);
    expect(file(desktop, 'file/twin.pdf').readAsStringSync(), 'second');
    final review = (await DeletionReview.load(mb))!;
    await review.choose(mb, keep: true);
    await sync(b, mb);
    await sync(a, ma);
    expect(file(phone, 'file/twin.pdf').readAsStringSync(), 'first');
    expect(file(desktop, 'file/twin.pdf').readAsStringSync(), 'second');
  });

  test('a different digest or unsafe file path cannot move another edition',
      () async {
    await _insertBookRow(a,
        title: 'Twin',
        filePath: 'file/twin.pdf',
        md5: digest('one'),
        coverPath: 'cover/../private');
    await put(phone, 'file/twin.pdf', 'two');
    await put(phone, 'private', 'safe');
    await phone.move(await get(a));
    final row = (await phone.entries()).single;
    expect(row.hasOriginal, isFalse);
    expect(file(phone, 'file/twin.pdf').readAsStringSync(), 'two');
    expect(file(phone, 'private').readAsStringSync(), 'safe');
    await phone.restore(row, allowMissing: true);
    expect((await get(a)).filePath, isNot('file/twin.pdf'));
    expect(file(phone, 'file/twin.pdf').readAsStringSync(), 'two');
  });

  test(
      'late metadata edits fail, a deliberate reimport of the same edition revives the row once',
      () async {
    Directory(p.join(documentPath, 'databases')).createSync(recursive: true);
    final db = await DBHelper().database;
    final bin = RecentlyDeleted(db);
    final id = await _insertBookRow(db,
        title: 'CBZ',
        filePath: 'file/vol.cbz',
        md5: digest('cbz'),
        position: 'page-6');
    await put(bin, 'file/vol.cbz', 'cbz');
    final active = await bookDao.selectBookById(id);
    await bin.move(active);
    await expectLater(bookDao.updateBook(active.copyWith(title: 'late save')),
        throwsStateError);
    expect((await bin.entries()).single.book.title, 'CBZ');
    await expectLater(
        bookDao.insertBook(active.copyWith(md5: digest('new edition'))),
        throwsStateError);
    await put(bin, 'file/vol.cbz', 'cbz');
    await bookDao.insertBook(active);
    await bin.reconcile();
    final restored = await bookDao.selectBookById(id);
    expect(restored.isDeleted, isFalse);
    expect(restored.deletedAtMs, isNull);
    expect(restored.lastReadPosition, 'page-6');
    expect(file(bin, 'file/vol.cbz').readAsStringSync(), 'cbz');
    expect(await bin.entries(), isEmpty);
  });

  test(
      'SQLite rollback leaves original and cover recoverable in both directions',
      () async {
    await _insertBookRow(a,
        title: 'Twin', filePath: 'file/twin.pdf', md5: digest('one'));
    await put(phone, 'file/twin.pdf', 'one');
    await put(phone, 'cover/c.png', 'image');
    await a.execute(
        "CREATE TRIGGER blocked BEFORE UPDATE ON tb_books WHEN NEW.is_deleted=1 BEGIN SELECT RAISE(ABORT, 'fixture'); END");
    await expectLater(
        phone.move(await get(a)), throwsA(isA<DatabaseException>()));
    expect((await get(a)).isDeleted, isFalse);
    expect(file(phone, 'file/twin.pdf').readAsStringSync(), 'one');
    expect(file(phone, 'cover/c.png').readAsStringSync(), 'image');
    await a.execute('DROP TRIGGER blocked');
    await phone.move(await get(a));
    await a.execute(
        "CREATE TRIGGER blocked BEFORE UPDATE ON tb_books WHEN NEW.is_deleted=0 BEGIN SELECT RAISE(ABORT, 'fixture'); END");
    final entry = (await phone.entries()).single;
    await expectLater(phone.restore(entry), throwsA(isA<DatabaseException>()));
    expect((await phone.entries()).single.hasOriginal, isTrue);
    expect(file(phone, 'file/twin.pdf').existsSync(), isFalse);
    expect(file(phone, 'cover/c.png').existsSync(), isFalse);
    await a.execute('DROP TRIGGER blocked');
    await phone.restore(entry);
    expect(file(phone, 'file/twin.pdf').readAsStringSync(), 'one');
    expect(file(phone, 'cover/c.png').readAsStringSync(), 'image');
  });

  test(
      'a reused filename must not backfill the checksum of a deleted legacy row',
      () async {
    final db = await _openTempAnxDb(p.join(root().path, 'legacy.db'));
    addTearDown(db.close);
    await _insertBookRow(db, title: 'Legacy', filePath: 'file/legacy.pdf');
    final bin = RecentlyDeleted(db);
    await put(bin, 'file/legacy.pdf', 'first');
    await bin.move(await get(db));
    await put(bin, 'file/legacy.pdf', 'reused');
    await SqliteSnapshotCodec.extractRawSnapshot(db,
        computeMissingLocalMd5: true);
    expect((await get(db)).md5, isNull);
    final entry = (await bin.entries()).single;
    await expectLater(bin.restore(entry), throwsA(isA<BookDeletionChanged>()));
    expect(file(bin, 'file/legacy.pdf').readAsStringSync(), 'reused');
    expect((await bin.entries()).single.hasOriginal, isTrue);
  });

  test(
      'a cached peer missing an entire restore and second deletion keeps only the newer deadline',
      () async {
    await _insertBookRow(a,
        title: 'Twin', filePath: 'file/book.epub', md5: digest('edition'));
    for (final bin in [phone, desktop]) {
      await put(bin, 'file/book.epub', 'edition');
      await put(bin, 'cover/c.png', 'cover');
    }
    await sync(a, ma);
    await sync(b, mb);
    await sync(a, ma);
    await phone.move(await get(a));
    await sync(a, ma);
    await sync(b, mb);
    final old = (await desktop.entries()).single;
    time = time.add(const Duration(days: 3));
    await phone.restore((await phone.entries()).single);
    await sync(a, ma);
    await phone.move(await get(a));
    await sync(a, ma);
    time = time.add(const Duration(days: 25));
    await sync(b, mb);
    await sync(b, mb);
    final latest = (await desktop.entries()).single;
    expect(latest.daysLeft, 5);
    expect(latest.hasOriginal, isTrue);
    await expectLater(
        desktop.restore(old), throwsA(isA<BookDeletionChanged>()));
    await desktop.restore(latest);
    await sync(b, mb);
    await sync(a, ma);
    expect(file(desktop, 'file/book.epub').readAsStringSync(), 'edition');
    expect(file(phone, 'cover/c.png').readAsStringSync(), 'cover');
  });
}
