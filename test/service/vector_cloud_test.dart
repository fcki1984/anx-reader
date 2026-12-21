import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/widgets/reading_page/semantic_index.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Dav implements SyncClientBase {
  @override
  final config = {
    'url': 'https://example.invalid/private/?token=hidden',
    'username': 'Alice',
    'password': 'secret'
  };
  final reject = <String>{};
  final files = <String, Uint8List>{};
  int reads = 0, writes = 0, listings = 0;
  bool offline = false, failDelete = false;
  void check() {
    if (offline) throw const SocketException('offline');
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    check();
    listings++;
    return [
      for (final e in files.entries)
        if (e.key.startsWith('$path/'))
          RemoteFile(
              name: e.key.substring(path.length + 1),
              isDir: false,
              size: e.value.length)
    ];
  }

  @override
  Future<bool> isExist(String path) async {
    check();
    return files.containsKey(path);
  }

  @override
  Future<void> remove(String path) async {
    check();
    if (failDelete) throw const SocketException('interrupted');
    files.remove(path);
  }

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    check();
    reads++;
    return files[remotePath];
  }

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) async {
    check();
    if (reject.contains(path)) throw const FormatException('bad data');
    writes++;
    files[path] = Uint8List.fromList(data);
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const model = LocalModel.bge;
  final index = BookIndex.instance;
  late Directory dir;
  late _Dav server;
  late VectorCloud cloud;
  late VectorJobs jobs;
  late Book a, b;
  Future<Book> sample(int id, String name) async {
    final book =
        Book.mock().copyWith(id: id, filePath: '$name.epub', title: name);
    final archive = Archive();
    for (final e in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><body><h1>A</h1><p>Private first phrase $name</p><h1>B</h1><p>Private second phrase $name</p></body></html>'
    }.entries) {
      archive.addFile(ArchiveFile.string(e.key, e.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    return book;
  }

  Future<void> seed(Book book, {int limit = 99, int dim = 0}) async {
    final key = await index.ensure(book);
    final batch = (await index.pending(key, model.key)).take(limit).toList();
    await index.cacheVectors(key, model.key, batch, [
      for (final (i, _) in batch.indexed)
        List.generate(model.dimensions, (j) => j == i + dim ? 1.0 : 0.0)
    ]);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    dir = await Directory.systemTemp.createTemp('index-cloud-');
    testDocumentsPathOverride = dir.path;
    testCacheDirOverride = dir;
    await initBasePath();
    server = _Dav();
    cloud = VectorCloud(server, allowed: (_) async => true);
    jobs = VectorJobs();
    a = await sample(81, 'Private-title');
    b = a.copyWith(id: 55, filePath: 'renamed.epub');
    await File(a.fileFullPath).copy(b.fileFullPath);
  });
  tearDown(() async {
    jobs.dispose();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await dir.delete(recursive: true);
  });

  test('account consent and automatic upload never travel with preferences',
      () async {
    final prefs = Prefs();
    final config = {
      'url': 'https://example.invalid',
      'username': 'A',
      'password': 'sample'
    };
    prefs.saveWebdavStatus(true);
    prefs.setSyncInfo(SyncProtocol.webdav, config);
    expect(VectorSettings.enabled, isFalse);
    await VectorSettings.enable(true);
    expect(VectorSettings.enabled, isTrue);
    expect(VectorSettings.upload, isFalse);
    expect(VectorSettings.download, isTrue);
    expect(VectorSettings.wifi, isTrue);
    await VectorSettings.setFlag('upload', true);
    final backup = await prefs.buildPrefsBackupMap();
    expect(
        backup.keys.where((k) => k.startsWith(VectorSettings.prefix)), isEmpty);
    prefs.setSyncInfo(SyncProtocol.webdav, {...config, 'username': 'B'});
    expect(VectorSettings.enabled, isFalse);
    await VectorSettings.enable(true);
    expect(VectorSettings.upload, isFalse);
    await VectorSettings.enable(false);
    expect(VectorSettings.enabled, isFalse);
  });

  Future<void> connect() async {
    Prefs().saveWebdavStatus(true);
    Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    await VectorSettings.enable(true);
    await VectorSettings.setFlag('wifi', false);
    SyncClientFactory.setClientForTesting(server);
    addTearDown(SyncClientFactory.resetCurrentClient);
  }

  test('estimate counts missing passages and one archive per edition', () {
    for (final m in LocalModel.values) {
      final bytes = VectorArchive.size(11, m.dimensions);
      final estimate = VectorEstimate(m)
        ..upload('same-edition', 11)
        ..upload('same-edition', 11)
        ..download(bytes, null, 0)
        ..download(bytes, 11, 6);
      expect(estimate.unknown, isFalse);
      expect(estimate.cloudBytes, bytes);
      expect(estimate.passages, 16);
      expect(estimate.localBytes, 16 * m.dimensions * 4);
      estimate.download(0, null, 0);
      expect(estimate.unknown, isTrue);
      expect(estimate.passages, 16);
      expect((VectorEstimate(m)..download(bytes + 1, 11, 0)).unknown, isTrue);
    }
  });

  test('retry just one failed book and keep other failures and successes',
      () async {
    final c = await sample(90, 'Second');
    final d = await sample(91, 'Third');
    for (final book in [a, c, d]) {
      await seed(book);
    }
    for (final book in [a, d]) {
      final digest = (await index.fileKey(book)).split(':').last;
      server.reject.add(CloudIndex.forBook(digest, model, 0).path);
    }
    final first = await jobs
        .run(VectorAction.upload, model: model, cloud: cloud, books: [a, c, d]);
    expect(first.sent, 1);
    expect(first.failed, 2);
    expect(jobs.issues.values.map((e) => e.title), [a.title, d.title]);
    expect(jobs.issues[a.id]?.failure, SyncFailure.data);
    server.reject.clear();
    await jobs.retryBook(c.id);
    expect(server.listings, 1);
    await jobs.retryBook(d.id);
    expect(jobs.issues.keys, [a.id]);
    expect(jobs.stats.sent, 2);
    expect(jobs.stats.failed, 1);
    expect(server.writes, 2);
    expect(first.sent, 1);
    expect(first.failed, 2);
    await jobs.resume();
    expect(server.writes, 3);
    expect(jobs.stats.sent, 3);
    expect(jobs.stats.skipped, 0);
    expect(jobs.issues, isEmpty);
    expect(jobs.canRetry, isFalse);
  });

  test('retrying a single batch failure cannot restore a cleared edition',
      () async {
    await seed(a);
    await seed(b);
    server.offline = true;
    await jobs
        .run(VectorAction.upload, model: model, cloud: cloud, books: [a, b]);
    server.offline = false;
    final digest = (await index.fileKey(a)).split(':').last;
    final item = CloudIndex.forBook(digest, model, 0);
    server.files[item.marker] = Uint8List.fromList([1]);
    await jobs.retryBook(a.id);
    expect(jobs.issues[a.id]?.skip, VectorSkip.cleared);
    expect(jobs.stats.failed, 1);
    expect(jobs.stats.skipped, 1);
    await jobs.resume();
    expect(server.files.keys, [item.marker]);
    expect(server.writes, 0);
    expect(jobs.stats.skipped, 2);
    expect(jobs.canRetry, isFalse);
  });

  test(
      'a different encoder is named, and a replaced file cannot use the archive',
      () async {
    await seed(a);
    await jobs.run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    await index.ensure(b);
    await jobs.run(VectorAction.download,
        model: LocalModel.e5, cloud: cloud, books: [b]);
    expect(jobs.issues[b.id]?.skip, VectorSkip.model);
    expect(jobs.issues[b.id]?.otherModel, model.title);
    await jobs.run(VectorAction.download,
        model: model, cloud: cloud, books: [b.copyWith(md5: '0' * 32)]);
    expect(jobs.issues[b.id]?.skip, VectorSkip.edition);
    expect(server.reads, 0);
    final replacement = await sample(99, 'Different edition');
    await File(replacement.fileFullPath).copy(b.fileFullPath);
    await jobs
        .run(VectorAction.download, model: model, cloud: cloud, books: [b]);
    expect(jobs.issues[b.id]?.skip, VectorSkip.edition);
    expect(server.reads, 0);
    expect(jobs.stats.received, 0);
  });

  test(
      'switching accounts discards a pending manual retry, even after returning',
      () async {
    await connect();
    await seed(a);
    server.offline = true;
    await jobs.run(VectorAction.upload,
        model: model, cloud: VectorCloud(VectorSettings.client()), books: [a]);
    expect(jobs.canRetry, isTrue);
    server.offline = false;
    Prefs().setSyncInfo(
        SyncProtocol.webdav, {...server.config, 'username': 'Bob'});
    expect(VectorSettings.enabled, isFalse);
    expect(jobs.currentSession, isFalse);
    Prefs().setSyncInfo(SyncProtocol.webdav, server.config);
    expect(jobs.canRetry, isFalse);
    await jobs.retryBook(a.id);
    await jobs.resume();
    expect(server.writes, 0);
    expect(server.listings, 0);
  });

  Future<void> waitFor(WidgetTester t, Finder finder) async {
    for (int i = 0; i < 120; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      if (finder.evaluate().isNotEmpty) return;
    }
    fail('Missing $finder');
  }

  testWidgets('the fourth failed book is visible and retries independently',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final batch = VectorJobs.instance;
    addTearDown(batch.dismiss);
    await t.runAsync(() async {
      await seed(a);
      server.offline = true;
      await batch.run(VectorAction.upload, model: model, cloud: cloud, books: [
        for (int i = 1; i < 4; i++) a.copyWith(id: i, title: 'Book $i'),
        a
      ]);
      server.offline = false;
    });
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: const Scaffold(
            body: SingleChildScrollView(child: IndexTaskCard()))));
    await t.pumpAndSettle();
    await t.tap(find.text('Failed or skipped books'));
    await t.pumpAndSettle();
    expect(find.text(a.title), findsOneWidget);
    expect(find.text('Retry all'), findsOneWidget);
    final target = find.descendant(
        of: find.widgetWithText(ListTile, a.title),
        matching: find.text('Retry'));
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await waitFor(t, find.textContaining('Up 1'));
    expect(batch.stats.failed, 3);
    expect(batch.issues, hasLength(3));
    expect(server.writes, 1);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'cloud preview includes the account, model, missing work and storage',
      (t) async {
    await connect();
    await t.runAsync(() async {
      await Directory('${dir.path}/databases').create(recursive: true);
      await DBHelper().initDB();
      final local = await sample(99, 'Local');
      local.id = await bookDao.save(local.copyWith(id: -1));
      await seed(local);
      b.id = await bookDao.save(b.copyWith(id: -1));
      await seed(b, limit: 1);
      await seed(a);
      await jobs
          .run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    });
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: CloudIndexesPage(storage: cloud, model: () async => model)));
    await waitFor(t, find.textContaining('Estimated extra cloud space'));
    expect(find.textContaining('example.invalid · Alice · #'), findsOneWidget);
    expect(find.textContaining(model.title), findsWidgets);
    expect(find.textContaining('encoding · 1'), findsOneWidget);
    expect(find.textContaining('local vectors · 2.0 KiB'), findsOneWidget);
    expect(find.textContaining('cloud space · 4.1 KiB'), findsOneWidget);
    expect(server.reads, 0);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(DBHelper.close);
  });

  testWidgets('reader uploads one book with automatic upload off and reuses it',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    addTearDown(VectorJobs.instance.dismiss);
    await connect();
    expect(VectorSettings.upload, isFalse);
    await t.runAsync(() => seed(a));
    Future<void> show(Book book) async {
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: ReaderIndex(
                key: ValueKey(book.id),
                dialog: true,
                book: book,
                model: () async => model)),
      ));
      await waitFor(t, find.text(model.title));
      expect(
          find.textContaining('example.invalid · Alice · #'), findsOneWidget);
      expect(find.textContaining('hidden'), findsNothing);
      expect(find.textContaining('secret'), findsNothing);
    }

    Future<void> tap(String label) async {
      final target = find.text(label);
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pump();
    }

    await show(a);
    expect(server.listings, 0);
    await tap('Upload index');
    await tap('Cancel');
    await t.pumpAndSettle();
    expect(server.writes, 0);
    await tap('Upload index');
    await tap('Confirm');
    await waitFor(t, find.textContaining('Up 1'));
    expect(server.writes, 1);
    expect(VectorSettings.upload, isFalse);
    await show(b);
    await tap('Download index');
    await waitFor(t, find.text('100% · 2 / 2'));
    expect(server.reads, 1);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  test('partial peer keeps existing vectors, repeated transfers do no work',
      () async {
    await seed(a);
    await seed(b, limit: 1, dim: 2);
    final up = await jobs
        .run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    expect(up.sent, 1);
    expect(up.bytes, VectorArchive.size(2, 512));
    expect(server.files.keys.single, isNot(contains(a.title)));
    expect(
        latin1.decode(server.files.values.single), isNot(contains('Private')));
    final key = await index.ensure(b);
    final down = await jobs
        .run(VectorAction.download, model: model, cloud: cloud, books: [b]);
    expect(down.received, 1);
    final vec = await index.packVectors(key, model.key, model.dimensions);
    expect(ByteData.sublistView(vec).getFloat32(64 + 8, Endian.little), 1);
    expect((await index.stats(key, model.key)).done, 2);
    final again = await jobs.run(VectorAction.sync,
        model: model,
        cloud: cloud,
        books: [a, b],
        upload: true,
        download: true);
    expect(again.skipped, 2);
    expect(server.reads, 1);
    expect(server.writes, 1);
  });

  test(
      'reset interrupted cleanup, stale peer stays suppressed until manual restore',
      () async {
    await seed(a);
    await seed(b);
    await jobs.run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    final other = VectorCloud(server, allowed: (_) async => true);
    final file = cloud.files.values.single;
    server.failDelete = true;
    await jobs.run(VectorAction.remove,
        model: null, cloud: cloud, books: [], removing: [file]);
    expect(jobs.canRetry, isTrue);
    expect(server.files, contains(file.marker));
    await other.refresh();
    expect(await other.download(file, file.bytes), isNull);
    server.failDelete = false;
    await jobs.resume();
    expect(server.files.keys, [file.marker]);
    expect(
        await other.publish(file,
            await index.packVectors(await index.ensure(a), model.key, 512)),
        isFalse);
    final reup = await jobs.run(VectorAction.sync,
        model: model, cloud: other, books: [b], upload: true);
    expect(reup.skipped, 1);
    expect(server.files.keys, [file.marker]);
    final restore = await jobs.run(VectorAction.upload,
        model: model, cloud: other, books: [b], restore: true);
    expect(restore.sent, 1);
    expect(server.files.keys, [file.path]);
    expect((await index.stats(await index.ensure(a), model.key)).done, 2);
  });

  test('network failure retry, pause between books and Wi-Fi guard', () async {
    final c = await sample(90, 'Second');
    await seed(a);
    await seed(c);
    server.offline = true;
    await jobs
        .run(VectorAction.upload, model: model, cloud: cloud, books: [a, c]);
    expect(jobs.error, SyncFailure.network);
    expect(jobs.canRetry, isTrue);
    server.offline = false;
    void stop() {
      if (jobs.running && !jobs.pausing && jobs.active == a.title) jobs.pause();
    }

    jobs.addListener(stop);
    await jobs.resume();
    jobs.removeListener(stop);
    expect(jobs.paused, isTrue);
    await jobs.resume();
    expect(server.files.length, 2);
    expect(server.writes, 2);
    final before = server.listings;
    await jobs.run(VectorAction.download,
        model: model,
        cloud: VectorCloud(server, allowed: (_) async => false),
        books: [b]);
    expect(jobs.blocked, isTrue);
    expect(server.listings, before);
  });

  test(
      'bad checksum, changed last passage, wrong edition and model fail closed',
      () async {
    await seed(a);
    final key = await index.ensure(a);
    final data = await index.packVectors(key, model.key, 512);
    final key2 = await index.ensure(b);
    final bad = Uint8List.fromList(data)..[90] = 123;
    await expectLater(
        index.unpackVectors(key2, model.key, 512, bad), throwsFormatException);
    await expectLater(index.unpackVectors(key2, 'old-model', 512, data),
        throwsFormatException);
    await expectLater(
        index.unpackVectors(key2, model.key, 384, data), throwsFormatException);
    final c = await sample(95, 'changed');
    await expectLater(
        index.unpackVectors(await index.ensure(c), model.key, 512, data),
        throwsFormatException);
    final store =
        PassageStore('${(await getAnxCacheDir()).path}/book_index.db');
    try {
      final parts = store.missingVectors(key2, model.key);
      store.replace(key2, [
        parts.first,
        BookPassage(
            text: 'different', chapter: 'B', locator: parts.last.locator)
      ]);
      expect(() => store.unpackVectors(key2, model.key, 512, data),
          throwsFormatException);
      expect(store.stats(key2, model.key).done, 0);
    } finally {
      store.close();
    }
  });

  test('never send incomplete data, unknown entries or a replacement edition',
      () async {
    await seed(a, limit: 1);
    server.files['${VectorCloud.root}/../../library.db'] = Uint8List(5);
    server.files['${VectorCloud.root}/junk.bin'] = Uint8List(5);
    await jobs.run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    expect(cloud.files, isEmpty);
    expect(server.writes, 0);
    await seed(a);
    await File((await sample(99, 'other')).fileFullPath).copy(a.fileFullPath);
    await jobs.run(VectorAction.upload, model: model, cloud: cloud, books: [a]);
    expect(server.writes, 0);
  });

  test('vector report can be reloaded without losing older sync history',
      () async {
    final store = SyncMetaStore(dbPathOverride: '${dir.path}/history.db');
    final report = SyncV2Report(
        completedAt: DateTime.now(),
        modules: {SyncV2Module.vectors: SyncV2Status.completed},
        vectors: VectorSummary()
          ..received = 2
          ..bytes = 4096);
    await report.save(store);
    final saved = await SyncV2Report.load(store);
    expect(saved!.vectors!.received, 2);
    expect(saved.vectors!.bytes, 4096);
    await store.close();
  });
  test('WebDAV directory metadata, upload, download and cleanup over loopback',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await http.close(force: true);
      HttpOverrides.global = old;
    });
    final base = '/${VectorCloud.root}';
    final files = <String, List<int>>{};
    final calls = <String>[];
    http.listen((req) async {
      final path = req.uri.path.replaceFirst(RegExp(r'/$'), '');
      final body = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      calls.add(req.method);
      final resp = req.response;
      switch (req.method) {
        case 'OPTIONS':
          resp.headers.set('DAV', '1, 2');
          resp.statusCode = 200;
          break;
        case 'PROPFIND':
          if (path != base && !files.containsKey(path)) {
            resp.statusCode = 404;
            break;
          }
          resp.statusCode = 207;
          resp.headers.contentType =
              ContentType('application', 'xml', charset: 'utf-8');
          resp.write('<d:multistatus xmlns:d="DAV:">');
          for (final p in [path, if (path == base) ...files.keys]) {
            resp.write('<d:response><d:href>$p</d:href><d:propstat><d:prop>'
                '<d:resourcetype>${p == base ? "<d:collection/>" : ""}</d:resourcetype>'
                '<d:getcontentlength>${files[p]?.length ?? 0}</d:getcontentlength>'
                '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>');
          }
          resp.write('</d:multistatus>');
          break;
        case 'PUT':
          files[path] = body;
          resp.statusCode = 201;
          break;
        case 'MOVE':
          final to = Uri.parse(req.headers.value('Destination')!).path;
          files[to] = files.remove(path)!;
          resp.statusCode = 201;
          break;
        case 'GET':
          resp.headers.contentType = ContentType.binary;
          resp.add(files[path]!);
          break;
        case 'DELETE':
          files.remove(path);
          resp.statusCode = 204;
          break;
        default:
          resp.statusCode = 405;
      }
      await resp.close();
    });
    final client = WebdavClient(
        url: 'http://127.0.0.1:${http.port}',
        username: 'test',
        password: 'test');
    final dav = VectorCloud(client, allowed: (_) async => true);
    await seed(a);
    await jobs.run(VectorAction.upload, model: model, cloud: dav, books: [a]);
    expect(jobs.stats.sent, 1, reason: '$calls ${jobs.error}');
    final fresh = VectorCloud(client, allowed: (_) async => true);
    await jobs
        .run(VectorAction.download, model: model, cloud: fresh, books: [b]);
    expect(jobs.stats.received, 1, reason: '$calls ${jobs.error}');
    final entry = fresh.files.values.single;
    expect(entry.bytes, VectorArchive.size(2, 512));
    await fresh.remove(entry);
    expect(files.keys, ['/${entry.marker}']);
    expect(calls, containsAll(['GET', 'PUT', 'PROPFIND', 'MOVE', 'DELETE']));
  });
  testWidgets('phone: opt in, inspect size, cancel or confirm cloud cleanup',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final prefs = Prefs();
    prefs.saveWebdavStatus(true);
    prefs.setSyncInfo(SyncProtocol.webdav, {
      'url': 'https://example.invalid',
      'username': 'A',
      'password': 'sample'
    });
    final item = CloudIndex.forBook('b' * 32, model, 1234);
    server.files[item.path] = Uint8List(1234);
    await t.runAsync(() async {
      await Directory('${dir.path}/databases').create(recursive: true);
      await DBHelper().initDB();
    });
    Future<void> wait() async {
      for (int i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
      }
    }

    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await wait();
    }

    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: CloudIndexesPage(storage: cloud)));
    await wait();
    expect(server.listings, 0);
    await tap(find.text('Enable WebDAV indexes'));
    expect(server.listings, 1);
    await t.scrollUntilVisible(find.text('Clear all cloud indexes'), 300,
        scrollable: find.byType(Scrollable).first, maxScrolls: 15);
    await wait();
    expect(find.textContaining('1.2 KiB'), findsWidgets);
    await tap(find.text('Clear all cloud indexes'));
    await tap(find.text('Cancel'));
    expect(server.files, contains(item.path));
    await tap(find.text('Clear all cloud indexes'));
    await tap(find.text('Delete'));
    expect(server.files.keys, [item.marker]);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    VectorJobs.instance.dismiss();
    await t.runAsync(DBHelper.close);
  });
  final models = Platform.environment['ANX_TEST_MODELS'];
  for (final m in LocalModel.values) {
    test('batch and cross-device reuse with ${m.title}', () async {
      final installer = ModelInstall(supportDirectory: () async => dir);
      await installer.importFiles(m, [
        File('$models/${m.name}/model.onnx'),
        File('$models/${m.name}/tokenizer.json')
      ]);
      final local = LocalIndex(installer: installer);
      final batch = VectorJobs(builder: local);
      final c = await sample(72, 'another');
      await batch.build([a, c], m);
      expect(batch.stats.built, 2);
      final up = await batch
          .run(VectorAction.upload, model: m, cloud: cloud, books: [a, c]);
      expect(up.sent, 2);
      final down = await batch
          .run(VectorAction.download, model: m, cloud: cloud, books: [b]);
      expect(down.received, 1);
      final x = await local.search(a, m, 'second');
      final y = await local.search(b, m, 'second');
      expect(y.map((p) => p.locator), orderedEquals(x.map((p) => p.locator)));
      expect(x, isNotEmpty);
      batch.dispose();
    }, skip: models == null ? 'Set ANX_TEST_MODELS' : false);
  }
}
