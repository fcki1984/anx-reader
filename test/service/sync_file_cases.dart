part of 'sync_v2_and_font_fix_test.dart';

class _FileModelInstall extends ModelInstall {
  @override
  Future<bool> installed(LocalModel model) async => model == LocalModel.bge;
}

class _FileTaskServer extends _FakeSyncV2WebdavClient {
  final uploads = <String>[];
  final downloads = <String>[];
  final errors = <String, Object>{};
  Future<void> Function(String path)? afterDownload;
  Future<void> Function()? afterListing;
  String username = 'reader';

  @override
  Map<String, dynamic> get config => {...super.config, 'username': username};

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    final files = await super.safeReadDir(path);
    if (path == '/anx/data/file') await afterListing?.call();
    return files;
  }

  @override
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    uploads.add(remotePath);
    if (errors[remotePath] case final Object error) throw error;
    return super.uploadFile(
      localPath,
      remotePath,
      replace: replace,
      ifMatchEtag: ifMatchEtag,
      ifNoneMatchAny: ifNoneMatchAny,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    ProgressCallback? onProgress,
  }) async {
    downloads.add(remotePath);
    final meta = await super.downloadFile(remotePath, localPath);
    onProgress?.call(1, 2);
    await afterDownload?.call(remotePath);
    // Simulate servers that fail after already delivering part of the body.
    if (errors[remotePath] case final Object error) throw error;
    return meta;
  }
}

void _bookFileCases(ProviderContainer container) {
  late _FileTaskServer server;
  late Sync sync;
  late Database db;

  setUp(() async {
    server = _FileTaskServer();
    SyncClientFactory.setClientForTesting(server);
    sync = container.read(syncProvider.notifier);
    db = await DBHelper().initDB();
  });

  Future<Book> sample(String name, {String? digest, String cover = ''}) async {
    final id = await _insertBookRow(db,
        title: name,
        filePath: 'file/$name',
        md5: digest,
        position: 'epubcfi(/6/4!/4/2)',
        percentage: .42,
        coverPath: cover);
    return bookDao.selectBookById(id);
  }

  Future<void> seed(String path, [List<int> data = const [1, 2, 3]]) async {
    await server.writeBytes('anx/data/$path', Uint8List.fromList(data));
  }

  DioException response(int status) {
    final request = RequestOptions(path: 'test');
    return DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: status),
    );
  }

  for (final status in [412, 401]) {
    test('syncData reports file HTTP $status and respects vector permissions',
        () async {
      final prefs = Prefs();
      prefs.setSyncInfo(
          SyncProtocol.webdav, {...server.config, 'password': 'test'});
      prefs.syncV2Enabled = true;
      prefs.syncCalibreBridgeEnabled = false;
      prefs.syncCompletedToast = false;
      await VectorSettings.enable(true);
      await VectorSettings.setFlag('upload', true);
      await VectorSettings.setFlag('wifi', false);
      sync.testModelInstall = _FileModelInstall();
      addTearDown(() => sync.testModelInstall = null);
      final first = await sample('conflict.epub', cover: 'cover/conflict.png');
      final second = await sample('normal.epub', cover: 'cover/normal.png');
      await seed(first.coverPath);
      await seed(second.coverPath);
      await File(first.fileFullPath).writeAsBytes([1, 2]);
      final text = File(getBasePath('sample.txt'));
      await text.writeAsString('第一章\nSample book with a local index');
      await (await convertFromTxt(text)).copy(second.fileFullPath);
      const model = LocalModel.bge;
      final index = BookIndex.instance;
      final key = await index.ensure(second);
      final passages = await index.pending(key, model.key);
      expect(passages, isNotEmpty);
      await index.cacheVectors(key, model.key, passages, [
        for (final _ in passages)
          List.generate(model.dimensions, (j) => j == 0 ? 1.0 : 0.0),
      ]);
      server.errors['anx/data/${first.filePath}'] = response(status);
      server.errors['anx/data/${first.coverPath}'] = response(status);
      final busy = <bool>[];
      final watch = container.listen(syncProvider, (_, next) {
        busy.add(next.isSyncing);
      });
      addTearDown(watch.close);
      Future<SyncV2Report> run() async {
        await sync.syncData(SyncDirection.both, null,
            trigger: SyncTrigger.manual);
        final report = await container.read(syncV2ReportProvider.future);
        return report!;
      }

      final report = await run();
      expect(report.failedModules, {SyncV2Module.files});
      expect(report.failedFiles, {
        first.coverPath:
            status == 401 ? SyncFailure.access : SyncFailure.conflict,
        if (status == 412) first.filePath: SyncFailure.conflict,
      });
      expect(sync.lastSyncV2Result?.report.failedFiles, report.failedFiles);
      expect(busy.last, isFalse);
      expect(busy.take(busy.length - 1), everyElement(isTrue));
      final vector =
          '${VectorCloud.root}/${key.split(':').last}_${model.key}.bin';
      if (status == 401) {
        expect(server.uploads, isEmpty);
        expect(report.vectors, isNull);
        expect(server.files, isNot(contains(vector)));
        return;
      }
      expect(report.uploaded,
          containsAll([SyncV2Module.files, SyncV2Module.vectors]));
      expect(report.applied, contains(SyncV2Module.files));
      expect(report.vectors?.sent, 1);
      expect(server.files[vector], isNotEmpty);
      expect(server.files['anx/data/${second.filePath}'], isNotEmpty);
      expect(await File(second.coverFullPath).exists(), isTrue);
      server.offline = true;
      expect((await run()).failedFiles, report.failedFiles);
      server.offline = false;
      server.errors.clear();
      final retried = await run();
      expect(retried.failedFiles, isEmpty);
      expect(retried.success, isTrue);
      expect(retried.vectors?.sent, 0);
      expect(
          server.uploads.where((f) => f.endsWith('normal.epub')), hasLength(1));
      expect(server.downloads.where((f) => f.endsWith('normal.png')),
          hasLength(1));
    });
  }

  test('412 on upload and download retain originals and continue other files',
      () async {
    final first = await sample('a.epub', cover: 'cover/a.jpg');
    final second = await sample('b.pdf', cover: 'cover/b.jpg');
    for (final book in [first, second]) {
      await File(book.fileFullPath).writeAsBytes([4, 5]);
      await seed(book.coverPath);
    }
    await sample('comic.cbz');
    await File(getBasePath('file/comic.cbz')).writeAsBytes([7, 8]);
    Prefs().syncComicFiles = false;
    server.afterFileListings = () => seed(first.filePath, [8, 9]);
    server.errors['anx/data/cover/a.jpg'] = response(412);
    final failed = <String, SyncFailure>{};
    int sent = 0, received = 0;
    final busy = <bool>[];
    final watch = container.listen(syncProvider, (_, next) {
      busy.add(next.isSyncing);
    });
    addTearDown(watch.close);
    await sync.syncFiles(
      onUpload: () => sent++,
      onDownload: () => received++,
      onFailure: (file, error) => failed[file] = error,
    );
    expect(failed, {
      first.filePath: SyncFailure.conflict,
      first.coverPath: SyncFailure.conflict,
    });
    expect(sent, 1);
    expect(received, 1);
    expect(server.files['anx/data/file/a.epub'], [8, 9]);
    expect(await File(first.fileFullPath).readAsBytes(), [4, 5]);
    expect(server.files['anx/data/file/b.pdf'], [4, 5]);
    expect(server.files, isNot(contains('anx/data/file/comic.cbz')));
    expect(await File(first.coverFullPath).exists(), isFalse);
    expect(await File(second.coverFullPath).readAsBytes(), [1, 2, 3]);
    expect(busy.last, isFalse);
    expect(busy.take(busy.length - 1), everyElement(isTrue));

    server.errors.clear();
    failed.clear();
    await sync.syncFiles(onFailure: (file, error) => failed[file] = error);
    expect(failed, isEmpty);
    expect(await File(first.coverFullPath).readAsBytes(), [1, 2, 3]);
    expect(server.uploads, ['anx/data/file/a.epub', 'anx/data/file/b.pdf']);
    expect(server.downloads, [
      'anx/data/cover/a.jpg',
      'anx/data/cover/b.jpg',
      'anx/data/cover/a.jpg',
    ]);
  });

  test('offline transfer leaves no false cover success and retries just gaps',
      () async {
    final first = await sample('one.epub', cover: 'cover/one.png');
    final other = await sample('two.epub');
    await seed(first.coverPath);
    await File(first.fileFullPath).writeAsBytes([7]);
    await File(other.fileFullPath).writeAsBytes([8]);
    for (final path in [first.coverPath, first.filePath]) {
      server.errors['anx/data/$path'] = const SocketException('Interrupted');
    }
    final failed = <String>[];
    await sync.syncFiles(onFailure: (file, error) {
      expect(error, SyncFailure.network);
      failed.add(file);
    });
    expect(failed, [first.coverPath, first.filePath]);
    expect(await getCoverDir().list().toList(), isEmpty);
    expect(container.read(syncProvider).isSyncing, isFalse);
    server.errors.clear();
    await sync.syncFiles();
    expect(server.uploads.where((f) => f.endsWith('two.epub')), hasLength(1));
    expect(server.files['anx/data/file/one.epub'], [7]);
    expect(await File(first.coverFullPath).readAsBytes(), [1, 2, 3]);
  });

  for (final status in [401, 403]) {
    test('HTTP $status stops file work and propagates to the sync runner',
        () async {
      final first = await sample('access.epub', cover: 'cover/access.jpg');
      await seed(first.coverPath);
      await File(first.fileFullPath).writeAsBytes([1]);
      final error = response(status);
      server.errors['anx/data/cover/access.jpg'] = error;
      final failed = <String, SyncFailure>{};
      await expectLater(
          sync.syncFiles(onFailure: (file, error) => failed[file] = error),
          throwsA(same(error)));
      expect(failed, {first.coverPath: SyncFailure.access});
      expect(server.uploads, isEmpty);
      expect(container.read(syncProvider).isSyncing, isFalse);
      expect(await getCoverDir().list().toList(), isEmpty);
    });
  }

  test(
      'a second book continues after GET 412 but not after revoked credentials',
      () async {
    final first = await sample('first.epub');
    final next = await sample('next.epub');
    await seed(first.filePath);
    await seed(next.filePath);
    const path = 'anx/data/file/first.epub';
    server.errors[path] = response(401);
    await sync.downloadMultipleBooks([first.id, next.id]);
    expect(server.downloads, [path]);
    expect(await getFileDir().list().toList(), isEmpty);
    server.errors[path] = response(412);
    await sync.downloadMultipleBooks([first.id, next.id]);
    expect(await File(first.fileFullPath).exists(), isFalse);
    expect(await File(next.fileFullPath).readAsBytes(), [1, 2, 3]);
    server.errors.clear();
    await sync.downloadMultipleBooks([first.id, next.id]);
    expect(
        server.downloads.where((p) => p.endsWith('next.epub')), hasLength(1));
    expect(await File(first.fileFullPath).readAsBytes(), [1, 2, 3]);
    expect(container.read(syncProvider).isSyncing, isFalse);
  });

  test('Windows library paths transfer under their portable file names',
      () async {
    final id = await _insertBookRow(db,
        title: 'Windows',
        filePath: r'file\windows.epub',
        coverPath: r'cover\windows.jpg');
    final book = await bookDao.selectBookById(id);
    final local = File(getBasePath('file/windows.epub'));
    final txt = File(getBasePath('windows.txt'));
    await txt.writeAsString('第一章\nBook from Windows');
    final bytes = await (await convertFromTxt(txt)).readAsBytes();
    await local.writeAsBytes(bytes);
    await seed('cover/windows.jpg');
    final transfers = <String>{};
    final watch = container.listen(syncProvider, (_, next) {
      if (next.fileName.isNotEmpty) transfers.add(next.fileName);
    });
    addTearDown(watch.close);
    await sync.syncFiles();
    expect(server.uploads, ['anx/data/file/windows.epub']);
    expect(server.downloads, ['anx/data/cover/windows.jpg']);
    expect(transfers, {'windows.jpg', 'windows.epub'});
    expect(await File(book.coverFullPath).readAsBytes(), [1, 2, 3]);
    expect((await container.read(syncStatusProvider.future)).both, [id]);
    await sync.releaseBook(book);
    expect(await local.exists(), isFalse);
    expect(await sync.downloadBook(book), isTrue);
    expect(await File(book.fileFullPath).readAsBytes(), bytes);
    expect((await extractEpub(book.fileFullPath)).map((p) => p.text).join(),
        contains('Book from Windows'));
  });

  test(
      'mixed separators never quarantine a live book or a path outside the library',
      () async {
    await _insertBookRow(db,
        title: 'Active',
        filePath: r'file\same.epub',
        coverPath: 'cover/same.jpg');
    await _insertBookRow(db,
        title: 'Deleted row',
        filePath: 'file/same.epub',
        coverPath: r'cover\same.jpg',
        isDeleted: true);
    await _insertBookRow(db,
        title: 'Malformed row',
        filePath: r'file\..\private.epub',
        coverPath: 'cover/../private.jpg',
        isDeleted: true);
    await _insertBookRow(db,
        title: 'Deleted Windows row',
        filePath: r'file\old.epub',
        coverPath: r'cover\old.jpg',
        isDeleted: true);
    const active = [
      'file/same.epub',
      'cover/same.jpg',
      'private.epub',
      'private.jpg'
    ];
    const removed = ['file/old.epub', 'cover/old.jpg'];
    for (final name in [...active, ...removed]) {
      await File(getBasePath(name)).writeAsString(name);
    }
    await sync.syncFiles();
    for (final name in active) {
      expect(await File(getBasePath(name)).readAsString(), name);
    }
    for (final name in removed) {
      expect(await File(getBasePath(name)).exists(), isFalse);
      expect(await File(getBasePath('.trash/sync/$name')).readAsString(), name);
      await File(getBasePath(name)).writeAsString('new');
    }
    await sync.syncFiles();
    for (final name in removed) {
      expect(await File(getBasePath(name)).readAsString(), 'new');
      expect(await File(getBasePath('.trash/sync/$name')).readAsString(), name);
    }
  });

  test('an invalid library path cannot upload or release an unrelated file',
      () async {
    final book = await sample('../private.epub');
    final outside = File(getBasePath('private.epub'));
    await outside.writeAsBytes([1, 2, 3]);
    final failed = <String, SyncFailure>{};
    await sync.syncFiles(onFailure: (file, error) => failed[file] = error);
    expect(failed, {book.filePath: SyncFailure.data});
    await sync.releaseBook(book);
    expect(await sync.downloadBook(book), isFalse);
    expect(await outside.readAsBytes(), [1, 2, 3]);
    expect(server.uploads, isEmpty);
    expect(server.downloads, isEmpty);
  });

  test('Windows paths and overlapping downloads keep the other task busy',
      () async {
    final first = await sample('long.epub');
    final second = await sample('short.epub');
    await seed(first.filePath);
    await seed(second.filePath);
    await container.read(syncStatusProvider.future);
    final status = container.read(syncStatusProvider.notifier);
    expect(await status.pathToBookId(r'C:\books\file\long.epub'), first.id);
    expect(await status.pathToBookId('/books/file/short.epub'), second.id);
    final started = Completer<void>();
    final resume = Completer<void>();
    server.afterDownload = (name) async {
      if (name.endsWith('long.epub')) {
        started.complete();
        await resume.future;
      }
    };
    final card = container.listen(
        bookDownloadProvider(
            downloadKey(first, SyncClientFactory.currentClient)),
        (_, __) {});
    addTearDown(card.close);
    final one = sync.downloadBook(first);
    expect(card.read()?.waiting, isTrue);
    await started.future;
    expect(card.read()?.remaining, 1);
    expect((await container.read(syncStatusProvider.future)).downloading,
        [first.id]);
    expect(await sync.downloadBook(second), isTrue);
    expect(card.read()?.remaining, 1);
    expect(container.read(syncProvider).isSyncing, isTrue);
    expect(container.read(syncProvider).fileName, 'long.epub');
    expect((await container.read(syncStatusProvider.future)).downloading,
        [first.id]);
    resume.complete();
    expect(await one, isTrue);
    expect(card.read(), isNull);
    expect(container.read(syncProvider).isSyncing, isFalse);
    expect(
        (await container.read(syncStatusProvider.future)).downloading, isEmpty);
  });

  test('a local import during download wins without opening the wrong edition',
      () async {
    final book = await sample('manual.epub');
    await seed(book.filePath);
    server.afterDownload = (_) async {
      await File(book.fileFullPath).writeAsBytes([9, 8, 7]);
    };
    expect(await sync.downloadBook(book), isFalse);
    expect(await File(book.fileFullPath).readAsBytes(), [9, 8, 7]);
    expect(await getFileDir().list().toList(), hasLength(1));
  });

  test('account changes discard late partial and cancel remaining book jobs',
      () async {
    final first = await sample('one.epub');
    final second = await sample('two.epub');
    await seed(first.filePath);
    await seed(second.filePath);
    server.afterDownload = (_) async {
      server.username = 'second';
      Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    };
    await sync.downloadMultipleBooks([first.id, second.id]);
    expect(server.downloads, ['anx/data/file/one.epub']);
    expect(await getFileDir().list().toList(), isEmpty);
    expect(container.read(syncProvider).isSyncing, isFalse);
  });

  test('account changes during listings cannot upload local books to a peer',
      () async {
    final book = await sample('pending.epub');
    await File(book.fileFullPath).writeAsBytes([1, 2]);
    server.afterFileListings = () async {
      server.username = 'second';
      Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    };
    await expectLater(sync.syncFiles(), throwsStateError);
    expect(server.uploads, isEmpty);
    expect(container.read(syncProvider).isSyncing, isFalse);
  });

  test('a failed listing cannot claim that both copies are missing', () async {
    final book = await sample('unknown.epub');
    final other = await sample('local.epub');
    await File(other.fileFullPath).writeAsBytes([1]);
    server.afterListing = () async => throw const SocketException('Offline');
    final offline = await container.read(syncStatusProvider.future);
    expect(offline.directoryKnown, isFalse);
    expect(offline.nonExistent, isEmpty);
    expect(offline.localOnly, isEmpty);
    server.afterListing = null;
    await seed(book.filePath);
    await container.read(syncStatusProvider.notifier).refresh();
    final online = await container.read(syncStatusProvider.future);
    expect(online.directoryKnown, isTrue);
    expect(online.remoteDetails[book.id]?.title, book.title);
    expect(online.remoteDetails[book.id]?.bytes, 3);
    expect(online.remoteOnly, [book.id]);
    expect(online.localOnly, [other.id]);
  });

  test('the previous list of downloadable IDs disappears on account change',
      () async {
    final book = await sample('remote.epub');
    await seed(book.filePath);
    final watch = container.listen(syncStatusProvider, (_, __) {});
    addTearDown(watch.close);
    expect((await container.read(syncStatusProvider.future)).remoteOnly,
        [book.id]);
    final other = _FileTaskServer()..username = 'other';
    SyncClientFactory.setClientForTesting(other);
    Prefs().setSyncInfo(SyncProtocol.webdav, other.config);
    expect(container.read(syncStatusProvider).valueOrNull?.remoteOnly, isEmpty);
    expect((await container.read(syncStatusProvider.future)).nonExistent,
        [book.id]);
  });

  test('a late download error stays on the original login and edition',
      () async {
    final book = await sample('other-account.epub', digest: 'first');
    await seed(book.filePath);
    final started = Completer<void>();
    final resume = Completer<void>();
    server.afterDownload = (_) async {
      started.complete();
      await resume.future;
    };
    final previous = SyncClientFactory.currentClient;
    final active = sync.downloadBook(book);
    await started.future;
    expect(
        container
            .read(bookDownloadProvider(downloadKey(book, previous)))
            ?.remaining,
        1);
    expect(
        container.read(bookDownloadProvider(
            downloadKey(book.copyWith(md5: 'other'), previous))),
        isNull);
    final other = _FileTaskServer()..username = 'other';
    SyncClientFactory.setClientForTesting(other);
    Prefs().setSyncInfo(SyncProtocol.webdav, other.config);
    final fresh = bookDownloadProvider(
        downloadKey(book, SyncClientFactory.currentClient));
    expect(container.read(fresh), isNull);
    resume.complete();
    expect(await active, isFalse);
    expect(container.read(fresh), isNull);
    expect(await getFileDir().list().toList(), isEmpty);
  });

  test('a late previous account listing cannot restore its book badges',
      () async {
    final book = await sample('old.epub');
    await seed(book.filePath);
    final started = Completer<void>();
    final resume = Completer<void>();
    final returned = Completer<void>();
    server.afterListing = () async {
      started.complete();
      await resume.future;
      returned.complete();
    };
    final watch = container.listen(syncStatusProvider, (_, __) {});
    addTearDown(watch.close);
    await started.future;
    final other = _FileTaskServer()..username = 'other';
    SyncClientFactory.setClientForTesting(other);
    Prefs().setSyncInfo(SyncProtocol.webdav, other.config);
    final fresh = await container.read(syncStatusProvider.future);
    expect(fresh.nonExistent, [book.id]);
    resume.complete();
    await returned.future;
    await container.pump();
    expect(
        (await container.read(syncStatusProvider.future)).remoteOnly, isEmpty);
  });

  test('comic permission revoked during GET discards the temporary copy',
      () async {
    final book = await sample('explicit.CBZ');
    await seed(book.filePath);
    server.afterDownload = (_) async => Prefs().syncComicFiles = false;
    expect(await sync.downloadBook(book), isFalse);
    expect(await getFileDir().list().toList(), isEmpty);
  });

  test('native EPUB refuses another edition and retries after a stale badge',
      () async {
    final book =
        await sample('shared.epub', digest: md5.convert([1, 2, 3]).toString());
    final card = container.listen(
        bookDownloadProvider(
            downloadKey(book, SyncClientFactory.currentClient)),
        (_, __) {});
    addTearDown(card.close);
    expect((await container.read(syncStatusProvider.future)).nonExistent,
        [book.id]);
    expect(await sync.downloadBook(book), isFalse);
    expect(card.read()?.issue, BookDownloadIssue.missing);
    await seed(book.filePath, [1, 2, 4]);
    expect(await sync.downloadBook(book), isFalse);
    expect(card.read()?.issue, BookDownloadIssue.mismatch);
    expect(await getFileDir().list().toList(), isEmpty);
    await seed(book.filePath);
    expect(await sync.downloadBook(book), isTrue);
    expect(card.read(), isNull);
    expect(await File(book.fileFullPath).readAsBytes(), [1, 2, 3]);
  });

  test('TXT uploads bind their source and exact EPUB bytes across retries',
      () async {
    final txt = File(getBasePath('test.txt'));
    await txt.writeAsString('第一章\nOriginal paragraphs');
    final epub = await convertFromTxt(txt);
    final book = await sample('converted.epub',
        digest: md5.convert(await txt.readAsBytes()).toString());
    final bytes = await epub.readAsBytes();
    final local = await epub.copy(book.fileFullPath);
    final remote = 'anx/data/${book.filePath}';
    server.errors[remote] = const SocketException('Interrupted upload');
    await expectLater(sync.syncFiles(), throwsA(isA<SocketException>()));
    final proof = server.files.keys.singleWhere((p) => p.endsWith('.sha256'));
    expect(
        ascii.decode(server.files[proof]!), sha256.convert(bytes).toString());
    expect(server.files, isNot(contains(remote)));
    server.errors.clear();
    final old = server.files[proof]!;
    final otherReceipt = ascii.encode(sha256.convert([1, 2, 3]).toString());
    await server.writeBytes(proof, otherReceipt);
    await expectLater(sync.syncFiles(), throwsFormatException);
    expect(server.files[proof], otherReceipt);
    expect(server.files, isNot(contains(remote)));
    await server.writeBytes(proof, old);
    await sync.syncFiles();
    expect(server.files[remote], bytes);
    await local.delete();

    // Same TXT, converted again with different generated EPUB identifiers.
    final regenerated = await (await convertFromTxt(txt)).readAsBytes();
    expect(regenerated, isNot(bytes));
    await seed(book.filePath, regenerated);
    expect(await sync.downloadBook(book), isFalse);
    expect(await local.exists(), isFalse);

    // Same filename and converter stylesheet, completely different text.
    await txt.writeAsString('第一章\nAnother novel');
    final other = await (await convertFromTxt(txt)).readAsBytes();
    await seed(book.filePath, other);
    await server.writeBytes(
        proof, ascii.encode(sha256.convert(other).toString()));
    expect(await sync.downloadBook(book), isFalse);
    expect(await local.exists(), isFalse);

    await seed(book.filePath, bytes);
    await server.remove(proof);
    expect(await sync.downloadBook(book), isFalse);
    await server.writeBytes(
        proof, ascii.encode(sha256.convert(bytes).toString()));
    expect(await sync.downloadBook(book), isTrue);
    expect(await local.readAsBytes(), bytes);
  });

  test('release of a newly imported TXT publishes its conversion checksum',
      () async {
    final txt = File(getBasePath('release.txt'));
    await txt.writeAsString('第一章\nOriginal text');
    final book = await sample('release.epub',
        digest: md5.convert(await txt.readAsBytes()).toString());
    final local = await (await convertFromTxt(txt)).copy(book.fileFullPath);
    final bytes = await local.readAsBytes();
    await sync.releaseBook(book);
    expect(await local.exists(), isTrue);
    expect(server.files, isEmpty);
    await sync.releaseBook(book, confirmUpload: (size, target) async {
      expect(size, bytes.length);
      expect(target, 'http://fake.local/…/anx/data/file/');
      return true;
    });
    expect(await local.exists(), isFalse);
    expect(server.files['anx/data/${book.filePath}'], bytes);
    final proof = server.files.keys.singleWhere((p) => p.endsWith('.sha256'));
    expect(
        ascii.decode(server.files[proof]!), sha256.convert(bytes).toString());
    await server.remove(proof);
    // A prior release on this device is independently verifiable.
    expect(await sync.downloadBook(book), isTrue);
    expect(await local.readAsBytes(), bytes);
  });

  test('legacy TXT template alone is insufficient to identify an edition',
      () async {
    final original =
        await createEpub('Test', 'Author', [Section('One', 'A', 1)]);
    final unrelated =
        await createEpub('Test', 'Author', [Section('One', 'B', 1)]);
    final book = await sample('legacy.epub',
        digest: md5.convert(utf8.encode('One\nA')).toString());
    await seed(book.filePath, await unrelated.readAsBytes());
    expect(await sync.downloadBook(book), isFalse);
    final local = await original.copy(book.fileFullPath);
    await sync.releaseBook(book);
    expect(await local.readAsBytes(), await original.readAsBytes());
    expect(server.uploads, isEmpty);
    expect(server.files.keys, ['anx/data/file/legacy.epub']);
  });

  test('missing remote waits for approval and rechecks file and account',
      () async {
    final book = await sample('pending.epub');
    final file = File(book.fileFullPath);
    await file.writeAsBytes([1, 2, 3]);
    var prompts = 0;
    await sync.releaseBook(book, confirmUpload: (size, target) async {
      prompts++;
      expect(size, 3);
      expect(target, 'http://fake.local/…/anx/data/file/');
      expect(server.uploads, isEmpty);
      return false;
    });
    await sync.releaseBook(book, confirmUpload: (_, __) async {
      prompts++;
      await file.writeAsBytes([3, 4, 5, 6]);
      return true;
    });
    await sync.releaseBook(book, confirmUpload: (_, __) async {
      prompts++;
      SyncClientFactory.setClientForTesting(_FakeSyncV2WebdavClient());
      return true;
    });
    expect(prompts, 3);
    expect(server.uploads, isEmpty);
    expect(await file.readAsBytes(), [3, 4, 5, 6]);
  });

  test('release checks the final remote version and requires upload permission',
      () async {
    final book = await sample('verify.epub');
    final file = File(book.fileFullPath);
    await file.writeAsBytes([1, 2, 3]);
    await sync.releaseBook(book);
    expect(await file.exists(), isTrue);
    expect(server.uploads, isEmpty);
    await seed(book.filePath);
    server.duringVerification = () {
      server.etags['anx/data/file/verify.epub'] = '"other-version"';
    };
    await sync.releaseBook(book);
    expect(await file.exists(), isTrue);
    server.duringVerification = null;
    server.etags.clear();
    await sync.releaseBook(book);
    expect(await file.exists(), isTrue);
  });

  test('same path with updated metadata cannot receive a stale download',
      () async {
    final book = await sample('changed.epub');
    await seed(book.filePath);
    server.afterDownload = (_) async {
      await db.update('tb_books', {'file_md5': 'another'},
          where: 'id=?', whereArgs: [book.id]);
    };
    expect(await sync.downloadBook(book), isFalse);
    expect(await getFileDir().list().toList(), isEmpty);
  });

  test('releasing one of two library rows cannot remove their shared file',
      () async {
    final book = await sample('shared.epub');
    final local = File(book.fileFullPath);
    await local.writeAsBytes([1, 2, 3]);
    await seed(book.filePath);
    await _insertBookRow(db,
        title: 'Older copy', filePath: r'file\shared.epub');
    await sync.releaseBook(book);
    expect(await local.readAsBytes(), [1, 2, 3]);
  });

  test('a different local edition cannot be uploaded through release',
      () async {
    final book =
        await sample('wrong.epub', digest: md5.convert([1, 2, 3]).toString());
    final local = File(book.fileFullPath);
    await local.writeAsBytes([1, 2, 4]);
    await sync.releaseBook(book);
    expect(await local.readAsBytes(), [1, 2, 4]);
    final failed = <String, SyncFailure>{};
    await sync.syncFiles(onFailure: (file, error) => failed[file] = error);
    expect(failed, {book.filePath: SyncFailure.data});
    expect(server.uploads, isEmpty);
  });

  test('release and retrieve keep notes, progress and the peer copy intact',
      () async {
    final book = await sample('local.epub');
    final file = File(book.fileFullPath);
    final txt = File(getBasePath('peer.txt'));
    await txt.writeAsString('第一章\nA readable peer copy');
    final bytes = await (await convertFromTxt(txt)).readAsBytes();
    await file.writeAsBytes(bytes);
    await db.insert('tb_notes', {
      'book_id': book.id,
      'content': 'One excerpt',
      'cfi': 'epubcfi(/6/4!/4/2)',
      'chapter': 'One',
      'type': 'highlight',
      'color': 'FFFF00',
      'reader_note': 'Keep this',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00',
    });
    final peer = await _openTempAnxDb(getBasePath('peer.db'));
    final a = SyncMetaStore(dbPathOverride: getBasePath('a.db'));
    final b = SyncMetaStore(dbPathOverride: getBasePath('b.db'));
    addTearDown(a.close);
    addTearDown(b.close);
    addTearDown(peer.close);
    Future<void> run(Database d, SyncMetaStore meta) async {
      final result = await SyncV2Engine(metaStore: meta).runMetadataSync(
        client: server,
        localDb: d,
        options: const SyncV2Options(
          enableCalibreBridge: false,
          computeMissingMd5: false,
        ),
      );
      expect(result.success, isTrue, reason: result.errorMessage);
    }

    await run(db, a);
    await run(peer, b);
    await sync.syncFiles();
    final pc = File(getBasePath('pc/copy.epub'));
    await server.downloadFile('anx/data/file/local.epub', pc.path);
    await sync.releaseBook(book);
    expect(await file.exists(), isFalse);
    await run(db, a);
    await run(peer, b);
    expect(await pc.readAsBytes(), bytes);
    expect((await extractEpub(pc.path)).map((p) => p.text).join(),
        contains('A readable peer copy'));
    expect((await container.read(syncStatusProvider.future)).remoteOnly,
        [book.id]);

    // Old rows without an MD5 can still verify the bytes they released.
    await seed(book.filePath, bytes.reversed.toList());
    expect(await sync.downloadBook(book), isFalse);
    expect(await file.exists(), isFalse);
    await seed(book.filePath, bytes);
    expect(await sync.downloadBook(book), isTrue);
    expect(await file.readAsBytes(), bytes);
    expect((await extractEpub(file.path)).map((p) => p.text).join(),
        contains('A readable peer copy'));
    for (final library in [db, peer]) {
      final row = (await library.query('tb_books')).single;
      expect(row['reading_percentage'], .42);
      expect(row['last_read_position'], 'epubcfi(/6/4!/4/2)');
      expect(row['is_deleted'], 0);
      expect(
          (await library.query('tb_notes')).single['reader_note'], 'Keep this');
    }
  });
}
