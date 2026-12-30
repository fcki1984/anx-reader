import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/embedding_bench/sample_book.dart';
import '../support/cloud_test_server.dart';
import '../support/cloud_wire_meter.dart';

typedef _Json = Map<String, dynamic>;

// Paragraph numbers are stable across different screen sizes and fonts.
String _anchor(int paragraph) => 'epubcfi(/6/2!/4/${paragraph * 2}/1:0)';

class _Visit {
  _Visit(this.url, String cookie, _Json identity)
      : headers = {
          'Cookie': cookie,
          'X-Anx-Client': 'web',
          'X-Anx-Device': identity['deviceId'],
          'X-Anx-Library': identity['libraryId'],
          'X-Anx-Generation': identity['generation'],
        };
  final String url;
  final Map<String, String> headers;

  Future<_Json> send(String method, String path,
      {_Json? data,
      int status = 200,
      Map<String, String> extra = const {}}) async {
    final req = http.Request(method, Uri.parse('$url/api/$path'))
      ..followRedirects = false
      ..headers
          .addAll({...headers, ...extra, 'Content-Type': 'application/json'});
    if (data != null) req.body = jsonEncode(data);
    final res = await http.Response.fromStream(await req.send());
    expect(res.statusCode, status, reason: '$method $path');
    return jsonDecode(utf8.decode(res.bodyBytes)) as _Json;
  }
}

Future<_Visit> _browser(String origin) async {
  final login = await http.post(Uri.parse('$origin/api/auth/login'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'mode': 'web', 'password': cloudTestPassword}));
  expect(login.statusCode, 200);
  return _Visit(origin, login.headers['set-cookie']!.split(';').first,
      jsonDecode(login.body) as _Json);
}

Future<void> _restart() async {
  await DBHelper.close();
  LibraryWorkspace.simulateRestart();
  await LibraryWorkspace.startApplication();
  await Prefs().initPrefs();
  await initBasePath();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'local 8 stays local while online 24 resumes at web 25 after a lost reply',
      () async {
    final root = await Directory.systemTemp.createTemp('online-handoff-');
    testDocumentsPathOverride = (await root.createTemp('local-')).path;
    testCacheDirOverride = await root.createTemp('cache-');
    SharedPreferences.setMockInitialValues({});
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await root.delete(recursive: true);
    });
    await _restart();
    expect(LibraryWorkspace.cloud, isFalse);
    await Prefs().prefs.setBool('autoAdjustReadingTheme', true);
    await Directory(getBasePath('databases')).create();
    final db = await DBHelper().database;
    const relative = 'file/reading.epub';
    final file = File(getBasePath(relative));
    writeEpub(file.path, [for (var i = 1; i <= 30; i++) '<p>渡口第$i段</p>'].join(),
        toc: '<a href="part.xhtml">渡口</a>');
    final source = await file.copy('${root.path}/reading.epub');
    final bytes = await file.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    final hash = md5.convert(bytes).toString();
    final id = await db.insert('tb_books', {
      'title': '渡口',
      'file_path': relative,
      'file_md5': hash,
      'is_deleted': 0,
      'last_read_position': _anchor(8),
      'reading_percentage': .08,
    });
    await db.insert('tb_notes', {
      'book_id': id,
      'type': 'highlight',
      'cfi': _anchor(8),
      'content': '渡口第8段',
      'reader_note': '只在本机',
    });

    final (server, origin) = await startCloudTestServer(root, 'server');
    addTearDown(() => stopCloudTestServer(server));
    final wire = await CloudWireMeter.open(origin);
    addTearDown(wire.close);
    final login = await CloudSyncClient.loginDevice(
      url: wire.url,
      password: cloudTestPassword,
      platform: 'android',
      deviceName: 'Handoff',
      useCertificateTrust: false,
    );
    await LibraryWorkspace.scheduleCloud(login.config);
    expect(LibraryWorkspace.cloud, isFalse);
    await _restart();
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    expect(Prefs().cloudSyncEnabled, isFalse);
    expect(Prefs().autoAdjustReadingTheme, isFalse);
    await expectLater(DBHelper().database, throwsStateError);
    final config = Prefs().cloudSyncConfig;
    final client = CloudSyncClient(
      baseUrl: config['url'],
      token: config['token'],
      deviceId: config['deviceId'],
      libraryId: config['libraryId'],
      generation: config['generation'],
      isCurrent: () => LibraryWorkspace.owns(config),
      useCertificateTrust: false,
    );
    addTearDown(client.close);
    final key = 'md5:$hash';
    final book = 'books/${Uri.encodeComponent(key)}';
    final web = await _browser(origin);
    final browserMe = await web.send('GET', 'auth/me');
    expect(browserMe['deviceId'], isNot(client.deviceId));
    expect(browserMe['libraryId'], client.libraryId);
    expect(browserMe['generation'], client.generation);
    final mismatch = await web.send('GET', 'books',
        status: 409, extra: {'X-Anx-Generation': 'wrong-generation'});
    expect(mismatch['error'], 'library_changed');

    late _Visit app;
    late _Json currentBook;
    late List<_Json> notes;
    var imported = false;
    late final OnlineConnection gate;
    gate = OnlineConnection(client, interval: Duration.zero,
        refresh: (seq, current) async {
      final cookie = await client.nativeVisit();
      final visit =
          _Visit(wire.url, '${NativeVisitCookie.name}=${cookie.value}', config);
      final identity = await visit.send('GET', 'auth/me');
      expect(identity['deviceId'], client.deviceId);
      expect(identity['latestSeq'], seq);
      if (!imported) {
        expect((await visit.send('GET', 'books'))['books'], isEmpty);
        return;
      }
      final latest = await visit.send('GET', book);
      final latestNotes = await visit.send('GET', '$book/notes');
      expect(gate.online, isFalse);
      if (!current()) return;
      app = visit;
      currentBook = latest;
      notes = (latestNotes['notes'] as List).cast<_Json>();
    });
    addTearDown(gate.dispose);
    // Import a separate synthetic copy, never mount the local shelf as an online library.
    expect(await gate.connect(), isTrue);
    final receipt = await gate.run(() => client.importBook(source));
    expect(receipt['bookKey'], key);
    imported = true;
    expect(await gate.connect(), isTrue);
    expect(notes, isEmpty);
    expect(currentBook['fileSha256'], digest);
    final original = await gate.run(() => http.get(
        Uri.parse('${wire.url}/api/$book/original?v=$digest'),
        headers: app.headers));
    expect(original.statusCode, 200);
    expect(original.bodyBytes, bytes);
    final stale =
        await gate.run(() => app.send('GET', '$book/file?v=old', status: 409));
    expect(stale['error'], 'source_changed');

    _Json position(int n, _Json base) => {
          'lastReadPosition': _anchor(n),
          'readingPercentage': n / 100,
          'baseProgressHlc': base['progressHlc'],
        };
    final at24 = await gate.run(() =>
        app.send('PATCH', '$book/progress', data: position(24, currentBook)));
    expect(at24['lastReadPosition'], _anchor(24));
    final annotation = {
      'cfi': _anchor(24),
      'content': '渡口第24段',
      'chapter': '渡口'
    };
    final initial = await gate.run(() => app.send('POST', '$book/notes',
        data: {...annotation, 'type': 'highlight', 'readerNote': '云端初稿'},
        status: 201,
        extra: {'X-Anx-Operation': 'handoff-highlight'}));
    final notePath = "notes/${initial['noteKey']}";
    final version = {'X-Anx-Base-Seq': "${initial['serverSeq']}"};

    // The timer reached the server. Delay delivery to the consumer across visits.
    final release = Completer<void>();
    final timer = {
      'deltaSeconds': 17,
      'idempotencyKey': 'handoff-time-00001',
      'date': '2026-03-01'
    };
    wire.reset();
    final acknowledged = Completer<void>();
    final lateReceipt = gate.run(() async {
      try {
        final result =
            await app.send('POST', '$book/reading-time', data: timer);
        acknowledged.complete();
        await release.future;
        return result;
      } catch (error, stack) {
        acknowledged.completeError(error, stack);
        rethrow;
      }
    });
    final rejected = expectLater(lateReceipt, throwsStateError);
    await acknowledged.future;
    wire.dropNextReply = true;
    final bookmark = {...annotation, 'type': 'bookmark', 'color': '0.24'};
    await expectLater(
        gate.run(() => app.send('POST', '$book/notes',
            data: bookmark,
            status: 201,
            extra: {'X-Anx-Operation': 'handoff-bookmark'})),
        throwsA(isA<http.ClientException>()));
    expect(gate.state, OnlineConnectionState.offline);
    expect(wire.requests,
        ['POST /api/$book/reading-time', 'POST /api/$book/notes']);
    wire.offline = true;
    wire.disconnect();
    await expectLater(
        gate.run(
            () => app.send('PATCH', '$book/progress', data: position(8, at24))),
        throwsStateError);
    await expectLater(
        gate.run(() => app.send('DELETE', notePath)), throwsStateError);
    expect(await gate.connect(), isFalse);
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    await expectLater(DBHelper().database, throwsStateError);

    final webBook = await web.send('GET', book);
    expect(webBook['lastReadPosition'], _anchor(24));
    expect(webBook['totalReadingSeconds'], 17);
    final at25 =
        await web.send('PATCH', '$book/progress', data: position(25, webBook));
    expect(at25['lastReadPosition'], _anchor(25));
    final revised = await web.send('PUT', notePath,
        data: {'bookKey': key, 'readerNote': '网页修订'},
        extra: {...version, 'X-Anx-Operation': 'handoff-revision'});
    wire.offline = false;
    expect(await gate.connect(), isTrue);
    release.complete();
    await rejected;
    expect(gate.online, isTrue);
    expect(wire.requests, [
      'POST /api/$book/reading-time',
      'POST /api/$book/notes',
      'GET /api/auth/me',
      'POST /api/auth/native-visit',
      'GET /api/auth/me',
      'GET /api/$book',
      'GET /api/$book/notes'
    ]);
    debugPrint(
        'PASS lost reply, no replay, gated reconnect: ${wire.requests.join(" → ")}');
    expect(currentBook['lastReadPosition'], _anchor(25));
    expect(currentBook['progressHlc'], at25['progressHlc']);
    expect(notes, hasLength(2));
    expect(
        notes.singleWhere((n) => n['type'] == 'bookmark')['cfi'], _anchor(24));
    expect(
        notes.singleWhere((n) => n['noteKey'] == initial['noteKey']), revised);
    expect(revised['readerNote'], '网页修订');
    expect(
        (await gate.run(() => app.send('POST', '$book/reading-time',
            data: timer)))['totalReadingSeconds'],
        17);
    await gate.run(() => app.send('PUT', notePath,
        data: {'readerNote': '过期版本'}, extra: version, status: 409));
    final currentNotes =
        (await web.send('GET', '$book/notes'))['notes'] as List;
    expect(currentNotes.singleWhere((n) => n['noteKey'] == initial['noteKey']),
        revised);
    final outdated = await gate.run(
        () => app.send('PATCH', '$book/progress', data: position(24, at24)));
    expect(outdated['progressHlc'], at25['progressHlc']);
    expect(outdated['lastReadPosition'], _anchor(25));
    await _checkDiscussionAndRestore(
        gate, app, web, book, currentBook, annotation);
    expect((await web.send('GET', '$book/notes'))['notes'],
        unorderedEquals(currentNotes.map(equals)));
    expect((await web.send('GET', book))['totalReadingSeconds'], 17);

    await LibraryWorkspace.scheduleLocal();
    expect(gate.online, isFalse);
    await _restart();
    expect(LibraryWorkspace.cloud, isFalse);
    expect(Prefs().autoAdjustReadingTheme, isTrue);
    final reopened = await DBHelper().database;
    final row = (await reopened.query('tb_books')).single;
    expect(row['last_read_position'], _anchor(8));
    expect(row['file_md5'], hash);
    expect(await File(getBasePath(relative)).readAsBytes(), bytes);
    expect((await reopened.query('tb_notes')).single['reader_note'], '只在本机');
    expect((await web.send('GET', book))['lastReadPosition'], _anchor(25));
    debugPrint(
        'PASS local 8 / online 24 / web 25 / local 8, revised note, bookmark, '
        'nested discussion, delete and restore, 17 seconds counted once');
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Future<void> _checkDiscussionAndRestore(OnlineConnection gate, _Visit app,
    _Visit web, String path, _Json book, _Json annotation) async {
  Future<_Json> thought(_Visit visit, String text, [_Json? parent]) =>
      visit.send('POST', '$path/notes', status: 201, data: {
        ...annotation,
        'type': 'thought',
        'readerNote': text,
        if (parent != null) 'replyTo': parent['thoughtId'],
      });
  final root = await gate.run(() => thought(app, '原文想法'));
  final child = await thought(web, '第一层回复', root);
  final nested = await gate.run(() => thought(app, '第二层回复', child));
  expect(child['replyTo'], root['thoughtId']);
  expect(nested['replyTo'], child['thoughtId']);
  final branch = {child['noteKey'] as String: child['serverSeq']};
  Future<void> remove(int status) async {
    await web.send('DELETE', "notes/${root['noteKey']}",
        status: status,
        extra: {'X-Anx-Base-Seq': "${root['serverSeq']}"},
        data: {'branch': branch});
  }

  // An old dialog has seen only the first reply. It must not delete the new one.
  await remove(409);
  expect((await web.send('GET', '$path/notes'))['notes'], hasLength(5));
  branch[nested['noteKey'] as String] = nested['serverSeq'];
  await remove(200);

  Map<String, String> version(_Json row) => {
        'X-Anx-Delete-Version': Uri.encodeComponent(row['deleteHlc'] as String),
      };
  final deleted =
      await gate.run(() => app.send('DELETE', path, extra: version(book)));
  expect(deleted['isDeleted'], isTrue);
  await web.send('POST', '$path/restore', extra: version(book), status: 409);
  final restored =
      await web.send('POST', '$path/restore', extra: version(deleted));
  expect(restored['isDeleted'], isFalse);
  expect(restored['fileSha256'], book['fileSha256']);
  expect(restored['lastReadPosition'], _anchor(25));
}
