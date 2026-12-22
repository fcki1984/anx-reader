import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Offset;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../fixtures/sync_handoff/books.dart';
import 'fake_sync_webdav.dart';

typedef Json = Map<String, dynamic>;

/// The Android drive target gets its two inputs via one compressed Gradle
/// define. The host test also takes this path before reopening the sender.
Json decodeHandoff(String input) =>
    jsonDecode(utf8.decode(gzip.decode(base64Decode(input)))) as Json;

const _files = [epubPath, pdfPath, comicPath];
const _localFiles = [
  ..._files,
  'databases/app_database.db',
  'databases/sync_meta.db',
];
const _first = '为什么选在天亮前靠岸？';
const _offline = '手机离线补记：留意潮汐。';
const _desktop = '电脑补记：查灯塔的时间。';
const _reply = '下一章听到了钟声。';
const _endpoint = 'https://search.invalid/search';
const _secret = 'handoff-test-secret-';
const _initialPage = ComicProgress(page: 2, total: 3, fraction: .25);
const _nextPage = ComicProgress(page: 3, total: 3, fraction: .625);

/// With [offline] false every stage requires the real host OS, and checks
/// the platform in the incoming production manifests. The offline test runs
/// precisely the same steps on one OS without impersonating either device.
class SyncHandoff {
  SyncHandoff({required this.offline});
  final bool offline;
  final _container = ProviderContainer();
  late final _sync = _container.read(syncProvider.notifier);
  late FakeSyncV2WebdavClient _server;
  late final _prefs = Prefs();
  late String _side;

  void dispose() {
    _container.dispose();
  }

  /// Each invocation uses a fresh directory. Only the return trip may
  /// restore the sender's SQLite library, identity, clocks and local edits.
  Future<Json> run(String step, {Json? cloud, Json? local}) async {
    final windows = step == 'windows';
    final returning = step == 'receive';
    expect(step, isIn(['send', 'windows', 'receive']));
    expect(local != null, returning);
    expect(cloud != null, step != 'send');
    if (!offline) {
      expect(Platform.operatingSystem, windows ? 'windows' : 'android');
    }
    final root = await Directory.systemTemp.createTemp('reader-handoff-');
    final dbPath = p.join(root.path, 'databases');
    final oldDbPath = Platform.isAndroid ? await getDatabasesPath() : null;
    try {
      testDocumentsPathOverride = root.path;
      testCacheDirOverride = Directory(p.join(root.path, 'cache'))
        ..createSync();
      testTempDirOverride = Directory(p.join(root.path, 'tmp'))..createSync();
      Directory(dbPath).createSync();
      if (Platform.isAndroid) await databaseFactory.setDatabasesPath(dbPath);
      expect(await getAnxDataBasesPath(), dbPath);
      // Restore the files before activating preference listeners. The sync
      // provider can reopen an account's report store on an account change.
      if (local != null) {
        getFileDir(path: root.path).createSync();
        for (final name in _localFiles) {
          final bytes = base64Decode(local[name]);
          await File(p.join(root.path, name)).writeAsBytes(bytes, flush: true);
        }
      }
      SharedPreferences.setMockInitialValues({
        if (local != null) 'pdfBookConfigs': local['pdfBookConfigs'] as String,
      });
      await _prefs.initPrefs();
      await initBasePath();
      _server = cloud == null
          ? FakeSyncV2WebdavClient()
          : FakeSyncV2WebdavClient.restore(cloud);
      await _configure(windows);
      SyncClientFactory.setClientForTesting(_server);
      _sync.resetSyncCoordinationForTesting();
      final meta = SyncMetaStore(accountScope: _prefs.syncAccountScope);
      try {
        if (returning) {
          expect(await meta.getKv('device_id'), _manifest('phone').deviceId);
        } else {
          await meta.setDeviceName(_side);
        }
      } finally {
        await meta.close();
      }
      final db = await DBHelper().initDB();
      Pdfrx.cacheDirectoryPath = testCacheDirOverride!.path;
      await pdfrxFlutterInitialize();
      if (windows) {
        _manifest('phone');
        expect(await bookDao.selectBooks(), isEmpty);
        // Force different local IDs so book-level settings must match by MD5.
        await db.insert('sqlite_sequence', {'name': 'tb_books', 'seq': 50});
        await _onDesktop();
      } else if (returning) {
        _manifest('pc');
        await _onReturn();
      } else {
        await _onPhone();
      }
      if (step == 'send') {
        await _close();
        for (final name in _localFiles.where((name) => name.endsWith('.db'))) {
          final db =
              await openDatabase(getBasePath(name), singleInstance: false);
          try {
            await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
          } finally {
            await db.close();
          }
        }
      }
      final snapshot = <String, dynamic>{
        if (!returning) 'cloud': _server.snapshot(),
        if (step == 'send')
          'local': {
            for (final name in _localFiles)
              name: base64Encode(await File(getBasePath(name)).readAsBytes()),
            'pdfBookConfigs': _prefs.prefs.getString('pdfBookConfigs'),
          },
      };
      // Exercise exactly the JSON boundary used by the integration driver.
      return jsonDecode(jsonEncode(snapshot)) as Json;
    } finally {
      await _close();
      SyncClientFactory.setClientForTesting(null);
      SyncDirtyTracker.instance.resetForTesting();
      testCacheDirOverride = testTempDirOverride = null;
      testDocumentsPathOverride = null;
      documentPath = '';
      if (oldDbPath != null) await databaseFactory.setDatabasesPath(oldDbPath);
      await root.delete(recursive: true);
    }
  }

  Future<void> _configure(bool windows) async {
    _side = windows ? 'pc' : 'phone';
    _prefs
      ..setSyncInfo(SyncProtocol.webdav,
          {..._server.config, 'password': '${_secret}webdav-$_side'})
      ..saveWebdavStatus(true)
      ..syncV2Enabled = true
      ..syncCalibreBridgeEnabled = false
      ..syncGeneralSettings = true
      ..syncComicFiles = true
      ..syncCompletedToast = false
      ..onlySyncWhenWifi = false;
    await _prefs.prefs.setString(
        'aiProviders',
        jsonEncode([
          {
            'id': 'demo',
            'title': 'Demo',
            'protocol': 'openai',
            'url': 'https://ai.invalid/v1',
            'model': 'sample-model',
            'models': ['sample-model'],
            'apiKeys': [
              {'id': 'test', 'key': '${_secret}ai-$_side'}
            ],
          }
        ]));
    expect(_prefs.syncAiApiKeys, isFalse);
    await PreferenceAccess.current().setEnabled(PreferenceGroup.search, true);
    if (!windows) {
      await PreferenceAccess.current().setEnabled(PreferenceGroup.books, true);
      await _setSearchKey();
    }
  }

  Future<void> _close() async {
    await _container.pump();
    await _sync.closeSyncV2StoreForTesting();
    await DBHelper.close();
  }

  DeviceManifest _manifest(String side) {
    final all = _server.files.entries
        .where((e) => e.key.endsWith('/manifest.json'))
        .map((e) => DeviceManifest.fromJson(jsonDecode(utf8.decode(e.value))));
    final found = all.singleWhere((manifest) => manifest.deviceName == side);
    final os = side == 'phone' ? 'android' : 'windows';
    expect(found.platform, offline ? Platform.operatingSystem : os);
    return found;
  }

  Future<void> _setSearchKey() async {
    await _prefs.prefs.setString(
        'localTavily',
        jsonEncode({
          'url': _endpoint,
          'apiKey': '${_secret}search-$_side',
          'enabled': true,
        }));
  }

  Future<void> _syncNow({SyncV2Module? interrupted}) async {
    await _sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    final meta = SyncMetaStore(accountScope: _prefs.syncAccountScope);
    late SyncV2Report report;
    try {
      report = (await SyncV2Report.load(meta))!;
    } finally {
      await meta.close();
    }
    expect(
        report.errors,
        {
          if (interrupted != null) interrupted: SyncFailure.network,
        },
        reason: _sync.lastSyncError);
    expect(report.success, interrupted == null);
    if (interrupted == null) {
      expect(report.published, isTrue);
      expect(report.modules[SyncV2Module.settings], SyncV2Status.completed);
    }
    final provider =
        (jsonDecode(_prefs.prefs.getString('aiProviders')!) as List).single;
    expect(provider['apiKeys'].single['key'], '${_secret}ai-$_side');
    expect(_prefs.getSyncInfo(SyncProtocol.webdav)['password'],
        '${_secret}webdav-$_side');
    for (final entry in _server.files.entries) {
      expect(utf8.decode(entry.value, allowMalformed: true),
          isNot(contains(_secret)),
          reason: entry.key);
    }
  }

  Future<void> _onPhone() async {
    for (final entry in makeBooks().entries) {
      await File(getBasePath(entry.key)).writeAsBytes(entry.value);
      final book = Book.mock().copyWith(
          id: -1,
          title: p.posix.basenameWithoutExtension(entry.key),
          filePath: entry.key,
          md5: md5.convert(entry.value).toString());
      book.id = await bookDao.insertBook(book);
      if (book.isPdf) {
        await _advance(book, PdfLocator.encodePageCfi(2), 2 / 3);
        _prefs.savePdfConfigForBook(
            book.id, const PdfConfig(rotationQuarterTurns: 1));
        await _mark(
            book,
            'ALPHA',
            PdfLocator.encodeSelectionAnchor(
                startPage: 2, startOffset: 0, endOffset: 5));
      } else if (book.isComic) {
        await _advance(book, _initialPage.encode(), _initialPage.percentage);
      } else {
        await _advance(book, firstPosition, .25);
        await bookNoteDao.addThought(
            bookId: book.id,
            cfi: selection,
            content: firstText,
            chapter: '码头',
            text: _first);
      }
    }
    await _syncNow();
    _manifest('phone');
    await _checkLibrary(advanced: false);
    await bookNoteDao.changeThought(await _rootThought(), _offline);
    _server.offline = true;
    await _syncNow(interrupted: SyncV2Module.library);
    expect((await _rootThought()).readerNote, _offline);
    expect(
        _server.files.entries
            .where((e) => e.key.endsWith('/state.json'))
            .map((e) => utf8.decode(e.value))
            .single,
        isNot(contains(_offline)));
  }

  Future<void> _onDesktop() async {
    await _syncNow();
    final search = jsonDecode(_prefs.prefs.getString('localTavily')!);
    expect(search, {'url': _endpoint, 'apiKey': '', 'enabled': false});
    await _setSearchKey();
    for (final book in await bookDao.selectBooks()) {
      expect(book.id, greaterThan(50));
      expect(await File(book.fileFullPath).exists(), isFalse);
      expect(await _sync.downloadBook(book), isTrue);
    }
    await PreferenceAccess.current().setEnabled(PreferenceGroup.books, true);
    await _syncNow();
    await _checkLibrary(advanced: false);
    final first = await _rootThought();
    expect(first.readerNote, _first);
    await bookNoteDao.changeThought(first, _desktop);
    await bookNoteDao.addThought(
        bookId: first.bookId,
        cfi: selection,
        content: firstText,
        chapter: first.chapter,
        text: _reply,
        replyTo: first.thoughtId);
    await _advance(await _book(epubPath), secondPosition, .75);
    await _advance(
        await _book(comicPath), _nextPage.encode(), _nextPage.percentage);
    final pdf = await _book(pdfPath);
    _prefs.savePdfConfigForBook(
        pdf.id, const PdfConfig(rotationQuarterTurns: 3));
    await _mark(
        pdf,
        'DELTA',
        PdfLocator.encodeRegionAnchor(
            pageNumber: 2, left: .65, top: .8, right: .9, bottom: .88));
    final prior = _manifest('pc').stateHash;
    _server.failNextManifestWrite = true;
    await _syncNow(interrupted: SyncV2Module.manifest);
    expect(_manifest('pc').stateHash, prior);
    await _syncNow();
    expect(_manifest('pc').stateHash, isNot(prior));
    await _checkLibrary(advanced: true);
    expect(jsonDecode(_prefs.prefs.getString('localTavily')!)['apiKey'],
        '${_secret}search-pc');
  }

  Future<void> _onReturn() async {
    expect((await _rootThought()).readerNote, _offline);
    await _checkLibrary(advanced: false);
    await _syncNow();
    await _checkLibrary(advanced: true);
    expect(jsonDecode(_prefs.prefs.getString('localTavily')!)['apiKey'],
        '${_secret}search-phone');
    final conflict = (await bookNoteDao.thoughtReviews()).single;
    expect(
        conflict.versions.heads.values, unorderedEquals([_offline, _desktop]));
    final root = await _rootThought();
    expect(conflict.note.thoughtId, root.thoughtId);
    await bookNoteDao.resolveThought(conflict, _desktop, keepAll: true);
    await _syncNow();
    await _syncNow();
    expect(await bookNoteDao.thoughtReviews(), isEmpty);
    final thoughts = await _thoughts();
    expect(thoughts.map((t) => t.readerNote),
        unorderedEquals([_offline, _desktop, _reply]));
    expect(thoughts.singleWhere((t) => t.readerNote == _reply).replyTo,
        root.thoughtId);
    expect(
        thoughts.singleWhere((t) => t.thoughtId == root.thoughtId).readerNote,
        _desktop);
    await _checkLibrary(advanced: true);
    final id = _manifest('phone').deviceId;
    final published = DeviceStateSnapshot.fromJson(jsonDecode(
        utf8.decode(_server.files['anx/sync_v2/devices/$id/state.json']!)));
    expect(published.computeSemanticHash(), _manifest('phone').stateHash);
    expect(
        published.notes.values
            .where((n) => n.type.startsWith(BookNote.thoughtPrefix))
            .map((n) => n.readerNote),
        unorderedEquals([_offline, _desktop, _reply]));
    expect(_server.files.keys.where((key) => key.endsWith('/manifest.json')),
        hasLength(2));
  }

  Future<Book> _book(String path) async => (await bookDao.selectBooks())
      .singleWhere((book) => book.filePath == path);

  Future<void> _advance(Book book, String cfi, double percent) async {
    expect(
        await bookDao.updateReadingProgress(
            bookId: book.id,
            lastReadPosition: cfi,
            readingPercentage: percent,
            updateTime: DateTime.now(),
            expectedFilePath: book.filePath,
            expectedMd5: book.md5),
        isTrue);
  }

  Future<void> _mark(Book book, String text, String cfi) async {
    await bookNoteDao.save(BookNote(
        bookId: book.id,
        content: text,
        chapter: '2',
        cfi: cfi,
        type: 'highlight',
        color: 'ff8800',
        createTime: DateTime.now(),
        updateTime: DateTime.now()));
  }

  Future<List<BookNote>> _thoughts() async =>
      bookNoteDao.selectBookNotesByBookId((await _book(epubPath)).id,
          includeThoughts: true);
  Future<BookNote> _rootThought() async =>
      (await _thoughts()).singleWhere((n) => n.replyTo == null);

  Future<void> _checkLibrary({required bool advanced}) async {
    final books = await bookDao.selectBooks();
    expect(books.map((b) => b.filePath), unorderedEquals(_files));
    for (final book in books) {
      final original = await File(book.fileFullPath).readAsBytes();
      expect(_server.files['anx/data/${book.filePath}'], original);
      expect(md5.convert(original).toString(), book.md5);
    }
    final epub = await _book(epubPath);
    final passages = await extractEpub(epub.fileFullPath);
    expect(passages.map((p) => p.text), [firstText, secondText]);
    expect(epub.lastReadPosition, advanced ? secondPosition : firstPosition);
    expect(epub.readingPercentage, advanced ? .75 : .25);
    for (final note in await _thoughts()) {
      expect(note.cfi, passages.first.locator);
      expect(note.content, passages.first.text);
    }
    final pdf = await _book(pdfPath);
    expect(PdfLocator.decodePageCfi(pdf.lastReadPosition), 2);
    expect(
        _prefs.pdfConfigForBook(pdf.id).rotationQuarterTurns, advanced ? 3 : 1);
    final marks = await bookNoteDao.selectBookNotesByBookId(pdf.id);
    expect(marks, hasLength(advanced ? 2 : 1));
    expect(
        PdfLocator.decodeSelectionAnchor(
            marks.singleWhere((n) => n.content == 'ALPHA').cfi),
        const PdfSelectionAnchor(
            startPage: 2, startOffset: 0, endPage: 2, endOffset: 5));
    if (advanced) {
      expect(
          PdfLocator.decodeRegionAnchor(
              marks.singleWhere((n) => n.content == 'DELTA').cfi),
          const PdfRegionAnchor(
              pageNumber: 2, left: .65, top: .8, right: .9, bottom: .88));
    }
    // Resolve against PDFium's actual offsets and rectangle geometry.
    final doc = await PdfDocument.openFile(pdf.fileFullPath);
    final manager = PdfAnnotationManager()
      ..attachDocument(doc)
      ..setNotes(marks);
    try {
      final page = doc.pages[1];
      final text = await page.loadStructuredText(ensureLoaded: true);
      for (final mark in marks) {
        final jump = await manager.resolveLocationForJump(mark.cfi);
        expect(jump.status, PdfAnnotationResolveStatus.exact);
        expect(jump.pageNumber, 2);
        final word =
            text.fragments.singleWhere((f) => f.text.trim() == mark.content);
        final point = word.bounds.center;
        expect(jump.rects.any((rect) => rect.containsPoint(point)), isTrue);
        expect(
            manager
                .hitTest(2, point,
                    normalizedPagePoint:
                        Offset(point.x / page.width, 1 - point.y / page.height))
                ?.note
                .id,
            mark.id);
      }
    } finally {
      manager.dispose();
      await doc.dispose();
    }
    final comic = await _book(comicPath);
    final archive = await ComicArchive.open(comic.fileFullPath);
    try {
      final progress = ComicProgress.parse(comic.lastReadPosition);
      expect(progress.total, archive.length);
      expect(progress.page, advanced ? 3 : 2);
      expect(progress.fraction, advanced ? .625 : .25);
      final page = progress.page - 1;
      expect(archive.names[page], advanced ? 'book/10.png' : 'book/2.png');
      expect(img.decodePng(await archive.page(page))!.getPixel(0, 0).r,
          advanced ? 200 : 40);
    } finally {
      await archive.close();
    }
  }
}
