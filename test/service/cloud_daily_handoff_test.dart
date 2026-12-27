import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show NoteTypeCodec;
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/cloud_test_server.dart';
import '../support/cloud_wire_meter.dart';

const _title = '灯塔日记';
const _quote = '潮声停了，灯塔还亮着。';
const _last = '风从北岸吹来，小船已经到家。';
const _offline = '离线重开后，我仍记得这盏灯。';
const _arrival = 'epubcfi(/6/8!/4/4/1:0)';

List<int> _epub() {
  const chapters = ['开航', '横渡', '灯塔', '北岸'];
  const paragraphs = ['码头边一片安静。', '手机停在渡口这一章。', _quote, _last];
  const html =
      '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>灯塔日记</title></head><body>';
  final book = Archive();
  final files = {
    'mimetype': 'application/epub+zip',
    'META-INF/container.xml':
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
    'package.opf': '''
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>$_title</dc:title><dc:identifier id="id">synthetic-lighthouse</dc:identifier><dc:language>zh</dc:language></metadata>
<manifest><item id="nav" properties="nav" href="toc.xhtml" media-type="application/xhtml+xml"/>
${[
      for (var i = 0; i < 4; i++)
        '<item id="ch$i" href="ch$i.xhtml" media-type="application/xhtml+xml"/>'
    ].join()}</manifest>
<spine>${[
      for (var i = 0; i < 4; i++) '<itemref idref="ch$i"/>'
    ].join()}</spine></package>''',
    'toc.xhtml': '$html<nav epub:type="toc"><ol>${[
      for (var i = 0; i < 4; i++)
        '<li><a href="ch$i.xhtml">${chapters[i]}</a></li>'
    ].join()}</ol></nav></body></html>',
    for (var i = 0; i < 4; i++)
      'ch$i.xhtml':
          '$html<h1>${chapters[i]}</h1><p>${paragraphs[i]}</p></body></html>',
  };
  files.forEach((name, text) => book.addFile(ArchiveFile.string(name, text)));
  return ZipEncoder().encode(book);
}

class _Peer {
  _Peer(this.root, this.url, this.platform);
  final Directory root;
  final String url;
  final String platform;
  late CloudSyncClient client;
  late SyncMetaStore meta;
  late Database db;
  late String docs;
  Map<String, Object> prefs = {};
  bool open = false;

  Future<void> start() async {
    SharedPreferences.setMockInitialValues(prefs);
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = Directory(p.join(root.path, 'cache'));
    if (prefs.isEmpty) {
      final login = await CloudSyncClient.loginDevice(
          url: url,
          password: cloudTestPassword,
          platform: platform,
          deviceName: 'daily-$platform',
          useCertificateTrust: false);
      await LibraryWorkspace.scheduleCloud(login.config);
    }
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    final config = Prefs().cloudSyncConfig;
    client = CloudSyncClient(
        baseUrl: config['url'],
        token: config['token'],
        deviceId: config['deviceId'],
        libraryId: config['libraryId'],
        generation: config['generation'],
        useCertificateTrust: false);
    await initBasePath();
    docs = await getAnxDocumentsPath();
    meta = SyncMetaStore(
        dbPathOverride: p.join(docs, 'sync_meta.db'),
        accountScope: Prefs().syncAccountScope);
    db = await databaseFactoryFfi.openDatabase(p.join(docs, 'app_database.db'),
        options: OpenDatabaseOptions(
            version: currentDbVersion,
            singleInstance: false,
            onCreate: (db, version) async {
              await DBHelper().onUpgradeDatabase(db, 0, version);
              await DBHelper.ensureNoteReferenceColumn(db);
              await DBHelper.ensureFolderOrderColumn(db);
              await DBHelper.ensureBookDeletionColumn(db);
            }));
    open = true;
  }

  Future<void> stop() async {
    if (!open) return;
    final raw = await SharedPreferences.getInstance();
    prefs = {for (final key in raw.getKeys()) key: raw.get(key)!};
    client.close();
    await meta.close();
    await db.close();
    open = false;
  }

  Future<Map<String, Object?>> row() async =>
      (await db.query('tb_books')).single;
  Future<CloudSyncResult> core() async => CloudSyncEngine(
          metaStore: meta, resolveBasePath: (rel) async => p.join(docs, rel))
      .runSync(
          client: client,
          localDb: db,
          options: CloudSyncOptions(
              syncBookBlobs: true, syncCovers: true, baseDirPath: docs));
  Future<void> history() async {
    final book = await row();
    final key = 'md5:${book['file_md5']}';
    final id = book['id'] as int;
    await SyncOptionalModules.syncAiHistory(
        client: client,
        metaStore: meta,
        localDeviceId: client.deviceId,
        localBookIdToKey: {id: key},
        bookKeyToLocalId: {key: id});
  }

  Future<void> sync() async {
    final result = await core();
    expect(result.success, isTrue, reason: result.errorMessage);
    expect(result.failedFiles, isEmpty);
    await history();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'Android reading → live Chromium discussion and branches → Windows offline reopen → same library',
      () async {
    sqfliteFfiInit();
    final tmp = await Directory.systemTemp.createTemp('anx-daily-handoff-');
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      await tmp.delete(recursive: true);
    });
    final (server, url) = await startCloudTestServer(tmp, 'server');
    addTearDown(() => stopCloudTestServer(server));
    final relay = await CloudWireMeter.open(url);
    addTearDown(relay.close);
    final a = _Peer(Directory(p.join(tmp.path, 'phone')), url, 'android');
    final b =
        _Peer(Directory(p.join(tmp.path, 'desktop')), relay.url, 'windows');
    addTearDown(a.stop);
    addTearDown(b.stop);
    await a.start();
    final bytes = _epub();
    final digest = md5.convert(bytes).toString();
    final key = 'md5:$digest';
    final file = File(p.join(a.docs, 'file/diary.epub'));
    await file.writeAsBytes(bytes);
    expect((await extractEpub(file.path)).any((r) => r.text.contains('手机停在渡口')),
        isTrue);
    String now() => DateTime.now().toUtc().toIso8601String();
    await a.db.insert('tb_books', {
      'id': 41,
      'title': _title,
      'author': '合成作者',
      'description': '',
      'cover_path': '',
      'file_path': 'file/diary.epub',
      'file_md5': digest,
      'last_read_position': 'epubcfi(/6/4!/4/4/1:0)',
      'reading_percentage': 0.42,
      'is_deleted': 0,
      'rating': 0.0,
      'group_id': 0,
      'create_time': now(),
      'update_time': now()
    });
    await a.db.insert('tb_reading_time',
        {'book_id': 41, 'date': '2026-02-01', 'reading_time': 18});
    await a.sync();
    expect((await a.client.lookupBook(key))!.blob.fileSha256,
        sha256.convert(bytes).toString());
    final calls = <Map>[];
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mock.close(force: true));
    final invalid = <String>[];
    mock.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      calls.add(body);
      if (req.headers.value('Authorization') != 'Bearer daily-fixture-only' ||
          req.uri.path != '/v1/chat/completions' ||
          body['model'] != 'lighthouse' ||
          body['stream'] != true) {
        invalid.add('${req.uri.path} ${body['model']} ${body['stream']}');
        req.response.statusCode = 400;
        await req.response.close();
        return;
      }
      final answer = switch (calls.length) {
        1 => '楼内回声',
        2 => '第一种解释 [1]。',
        3 => '第二种解释 [1]。',
        4 => '另一条分支 [1]。',
        _ => '从原分支追问完成 [1]。',
      };
      req.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      req.response.write('data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'content': answer,
                  'reasoning_content': 'INTERNAL_FIXTURE'
                }
              }
            ]
          })}\n\ndata: [DONE]\n\n');
      await req.response.close();
    });
    final config = await http.put(Uri.parse('$url/api/services/config'),
        headers: {
          'Authorization': 'Bearer ${a.client.token}',
          'X-Anx-Library': a.client.libraryId,
          'X-Anx-Generation': a.client.generation,
          'Content-Type': 'application/json'
        },
        body: jsonEncode({
          'ai': {
            'activeProviderId': 'demo',
            'providers': [
              {
                'id': 'demo',
                'name': '本机回环',
                'model': 'lighthouse',
                'protocol': 'openai',
                'apiKey': 'daily-fixture-only',
                'baseUrl': 'http://127.0.0.1:${mock.port}/v1'
              }
            ]
          }
        }));
    expect(config.statusCode, 200, reason: config.body);
    expect(calls, isEmpty);
    stdout.writeln(
        'PASS A id 41 · Flutter SQLite, EPUB, chapter 2 at 42%, 18 s, SHA-256 verified');
    Future<void> browser(String stage) async {
      final r = await Process.run('node', [
        'scripts/cloud_browser_daily_handoff.mjs',
        stage
      ], environment: {
        'FONTCONFIG_FILE': '/etc/fonts/fonts.conf',
        'ANX_SYNTHETIC_PORT': '${Uri.parse(url).port}',
        'ANX_SYNTHETIC_PW': cloudTestPassword,
        'ANX_SYNTHETIC_BOOK': key,
        'ANX_SYNTHETIC_LIBRARY': a.client.libraryId
      });
      stdout.writeln(r.stdout);
      expect(invalid, isEmpty);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }

    await browser('start');
    expect(calls, hasLength(4));
    String prompt(int n) => jsonEncode(calls[n]['messages']);
    expect(prompt(0), contains('网页写下的想法'));
    expect(prompt(1), contains(_quote));
    expect(prompt(2), contains('第一种解释'));
    expect(prompt(2), contains('灯光为何还在'));
    expect(prompt(3), isNot(contains('第二种解释')));
    final remote = (await a.client.lookupBook(key))!.record;
    expect(remote.lastReadPosition, startsWith('epubcfi(/6/6'));
    final visible = remote.lastReadPosition;
    final fraction = remote.readingPercentage;
    await a.stop();
    await b.start();
    expect(a.client.deviceId, isNot(b.client.deviceId));
    expect(b.client.libraryId, a.client.libraryId);
    expect(b.client.generation, a.client.generation);
    expect(await b.db.query('tb_books'), isEmpty);
    expect(await AiHistoryStore.readHistory(), isEmpty);
    await b.sync();
    final pc = await b.row();
    expect(pc['id'], isNot(41));
    expect(pc['last_read_position'], visible);
    expect(pc['reading_percentage'], fraction);
    final pcId = pc['id'] as int;
    final original = File(p.join(b.docs, pc['file_path'] as String));
    expect(await original.exists(), isFalse);
    await b.client.downloadBookFile(
        bookKey: key,
        destPath: original.path,
        expectedSha256: sha256.convert(bytes).toString());
    expect(
        (await extractEpub(original.path)).any((r) => r.text.contains(_quote)),
        isTrue);
    final discussion = await b.db.query('tb_notes');
    expect(discussion, hasLength(3));
    final post = discussion.singleWhere((r) => r['reader_note'] == '网页写下的想法');
    final anchor = post['cfi'];
    Future<void> check(_Peer dev,
        {required String thought,
        required int count,
        required String position}) async {
      final row = await dev.row();
      expect(row['last_read_position'], position);
      final times = await dev.db.query('tb_reading_time');
      expect(times.every((r) => r['book_id'] == row['id']), isTrue);
      expect(times.fold<int>(0, (n, r) => n + (r['reading_time'] as int)),
          greaterThanOrEqualTo(23));
      final notes = await dev.db.query('tb_notes');
      expect(notes, hasLength(3));
      expect(
          notes.every((n) =>
              n['content'] == _quote &&
              n['book_id'] == row['id'] &&
              n['cfi'] == anchor),
          isTrue);
      String type(String text) =>
          notes.singleWhere((n) => n['reader_note'] == text)['type'] as String;
      expect(
          notes
              .map((n) => NoteTypeCodec.thoughtId(n['type'] as String))
              .whereType<String>()
              .toSet(),
          hasLength(3));
      expect(NoteTypeCodec.thoughtId(type(thought)),
          NoteTypeCodec.thoughtId(post['type'] as String));
      expect(NoteTypeCodec.isAiThought(type(thought)), isFalse);
      final reply = type('楼内回声');
      expect(NoteTypeCodec.isAiThought(reply), isTrue);
      expect(NoteTypeCodec.replyTo(reply),
          NoteTypeCodec.thoughtId(type('@AI 灯光还有什么含义')));
      final entry = (await AiHistoryStore.readHistory()).single;
      expect(entry.bookId, row['id']);
      expect(entry.bookKey, key);
      expect(entry.messages, hasLength(count));
      expect(entry.branchTips, hasLength(2));
      final words = entry.messages.map((e) => e.contentAsString).toList();
      expect(words.join(), isNot(contains('INTERNAL_FIXTURE')));
      final first = words.indexWhere((s) => s.contains('第一种解释'));
      final second = words.indexWhere((s) => s.contains('第二种解释'));
      final alt = words.indexWhere((s) => s.contains('另一条分支'));
      expect(first, greaterThan(0));
      expect(alt, greaterThan(0));
      expect(second, greaterThan(0));
      int parent(int i) => entry.messageParents[i] ?? i - 1;
      expect(parent(second), parent(alt));
      expect(parent(parent(second)), first);
      expect(entry.evidence[first]!.citations.first.snapshot, _quote);
      expect(
          entry.evidence[first]!.citations.first.source!.fingerprint, digest);
      if (count == 7) {
        final finalAnswer = words.indexWhere((s) => s.contains('从原分支追问完成'));
        expect(finalAnswer, greaterThan(0));
        expect(parent(parent(finalAnswer)), second);
        expect(entry.branchTips, unorderedEquals([alt, finalAnswer]));
      }
      expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    }

    await check(b, thought: '网页写下的想法', count: 5, position: visible);
    stdout.writeln(
        'PASS B id $pcId · downloaded exact EPUB, chapter 3 ${fraction.toStringAsFixed(4)}; human and AI posts, parent, quote and two branches match');
    final id = (await AiHistoryStore.readHistory()).single.id;
    relay.offline = true;
    relay.disconnect();
    await b.db.update(
        'tb_books',
        {
          'reading_percentage': 0.88,
          'last_read_position': _arrival,
          'update_time': now()
        },
        where: 'id=?',
        whereArgs: [pcId]);
    await b.db.update(
        'tb_notes', {'reader_note': _offline, 'update_time': now()},
        where: 'id=?', whereArgs: [post['id']]);
    await AiHistoryStore.setTags(id, ['离线核对']);
    expect((await b.core()).failure, SyncFailure.network);
    await expectLater(
        b.history(),
        throwsA(predicate<Object>(
            (e) => SyncFailure.classify(e) == SyncFailure.network)));
    final identity = b.client.deviceId;
    await b.stop();
    await b.start();
    expect(b.client.deviceId, identity);
    expect((await b.row())['reading_percentage'], 0.88);
    expect((await AiHistoryStore.readHistory()).single.tags, ['离线核对']);
    await check(b, thought: _offline, count: 5, position: _arrival);
    expect(
        (await extractEpub(original.path)).any((r) => r.text.contains(_last)),
        isTrue);
    expect((await b.core()).failure, SyncFailure.network);
    relay.offline = false;
    await b.sync();
    await b.sync();
    await b.stop();
    await a.start();
    expect((await a.row())['reading_percentage'], 0.42);
    await a.sync();
    expect((await a.row())['reading_percentage'], 0.88);
    await check(a, thought: _offline, count: 5, position: _arrival);
    expect((await AiHistoryStore.readHistory()).single.tags, ['离线核对']);
    stdout.writeln(
        'PASS B reopened offline with SQLite and history on disk; 88%, thought and tag synchronized twice without duplication, A received all three');
    await browser('return');
    expect(calls, hasLength(5));
    expect(prompt(4), contains('第二种解释'));
    expect(prompt(4), isNot(contains('另一条分支')));
    expect(prompt(4), contains('原来的回答'));
    await a.sync();
    final position = (await a.row())['last_read_position'] as String;
    expect(position, startsWith('epubcfi(/6/8'));
    await check(a, thought: _offline, count: 7, position: position);
    final versions =
        (await AiHistoryStore.readHistory()).single.messageVersions;
    await a.stop();
    await b.start();
    await b.sync();
    await check(b, thought: _offline, count: 7, position: position);
    expect((await AiHistoryStore.readHistory()).single.messageVersions,
        unorderedEquals(versions));
    expect((await AiHistoryStore.readHistory()).single.tags, ['离线核对']);
    expect(calls, hasLength(5));
    stdout.writeln(
        'PASS web continued original answer only, A and B have identical seven message versions, quote, siblings and note ownership; five authorized local requests');
  },
      skip: Platform.environment['CHROME'] == null
          ? 'Set CHROME and PLAYWRIGHT to run the synthetic three-peer handoff'
          : false,
      timeout: const Timeout(Duration(minutes: 7)));
}
