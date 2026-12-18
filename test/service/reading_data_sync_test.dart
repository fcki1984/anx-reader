import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/settings_webdav.dart';

const account = {'url': 'https://example.test/books', 'username': 'reader'};

class _Dav extends SettingsWebDav {
  @override
  Map<String, dynamic> config = account;
  void Function()? onRead;
  @override
  Future<Uint8List?> readBytes(String remotePath) {
    onRead?.call();
    return super.readBytes(remotePath);
  }
}

class _Device {
  _Device(this.id, this.root, this.client);
  final String id;
  final Directory root;
  final _Dav client;
  late final meta = SyncMetaStore(dbPathOverride: '${root.path}/db.sqlite');
  late final data = ReadingDataStore(support: () => Future.value(root));
  late final service = ReadingDataSync(meta, store: data);
  late SharedPreferences prefs;
  int uploads = 0, applies = 0;
  void use() => Prefs().prefs = prefs;
  Future<void> start() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setSyncInfo(SyncProtocol.webdav, account);
    Prefs().saveWebdavStatus(true);
    prefs = Prefs().prefs;
    await meta.setKv('device_id', id);
    expect(ReadingData.enabled, isEmpty);
    for (final kind in ReadingData.values) {
      await kind.enable(ReadingData.account!, true);
    }
  }

  Future<void> sync(ReadingData kind) async {
    use();
    await service.sync(
        account: ReadingData.account!,
        kind: kind,
        client: client,
        device: id,
        peers: [if (id != 'A') 'A', if (id != 'B') 'B', 'legacy'],
        onApplied: () => applies++,
        onUploaded: () => uploads++);
  }

  Future<void> all() async {
    for (final kind in ReadingData.values) {
      await sync(kind);
    }
  }

  Future<void> seed() async {
    use();
    await prefs.setString(
        'localReadingSkill.sessionRole.my-chat', 'never-send');
    await prefs.setString('localEpubOutline.33.file', 'never-send');
    await prefs.setString('localChatScene.searchAgent.web', 'never-send');
    await prefs.setString('localReadingMemory.job', 'never-send');
    for (final skill in [false, true]) {
      await CompanionCatalog.save(
          skill: skill, draft: (name: 'role-$id', body: 'never-send'));
      final old = CompanionCatalog.items(skill: skill).single;
      await CompanionCatalog.save(
          skill: skill,
          draft: (name: 'role-$id', body: 'instruction-$id'),
          original: old);
    }
    await CompanionCatalog.selectRole(
        CompanionCatalog.items(skill: false).single);
    await PersonalMemory(
        id == 'A' ? '10' : '20', 'memo-$id', ['fiction'], true, 'never-send',
        originals: const [
          PersonalMemory('9', 'never-send', [], true, null),
        ]).save();
    await Prefs().applyChapterRules([
      ChapterSplitRule(
          id: 'custom_$id',
          name: id,
          pattern: '^Vol $id',
          samples: const ['Vol A']),
    ]);
    await TextReplacement.save(
        [TextReplacement('find-$id', id, book: readingDigest('md5:$id'))]);
    await OcrStore.saveConfig(
        url: 'https://example.test',
        token: 'never-send',
        engine: OcrEngine.local,
        supportDirectory: data.support);
    final ocr = OcrStore('file-$id', supportDirectory: data.support);
    await ocr.save(1, const [OcrLine(text: 'never-send', box: Rect.zero)]);
    await ocr.saveJob({'private': 'never-send'});
    await ocr.save(
        2,
        [
          OcrLine(
              text: 'correction-$id', box: const Rect.fromLTRB(.1, .2, .3, .4))
        ],
        corrected: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Dav dav;
  late _Device a, b;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('reading-data-');
    dav = _Dav();
    a = _Device('A', Directory('${root.path}/a'), dav);
    b = _Device('B', Directory('${root.path}/b'), dav);
    await a.start();
    await b.start();
  });
  tearDown(() async {
    await a.meta.close();
    await b.meta.close();
    await root.delete(recursive: true);
  });

  test(
      'WebDAV stops retries when opt-in is revoked, then sends only the selected module',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await http.close(force: true);
      HttpOverrides.global = old;
    });
    final client = WebdavClient(
        url: 'http://127.0.0.1:${http.port}',
        username: 'test',
        password: 'test');
    const kind = ReadingData.memories;
    await a.seed();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    final scope = ReadingData.account!;
    final files = <String, List<int>>{};
    final puts = <String>[];
    http.listen((request) async {
      final path = request.uri.path;
      final data = await request
          .fold(<int>[], (List<int> parts, chunk) => parts..addAll(chunk));
      final response = request.response;
      switch (request.method) {
        case 'OPTIONS':
          response.headers.set('DAV', '1, 2');
        case 'GET':
          if (files.containsKey(path)) {
            response.add(files[path]!);
          } else {
            response.statusCode = 404;
          }
        case 'PUT':
          puts.add(path);
          if (puts.length == 1) {
            await kind.enable(scope, false);
            response.statusCode = 503;
          } else {
            files[path] = data;
            response.statusCode = 201;
          }
        case 'DELETE':
          files.remove(path);
          response.statusCode = 204;
        case 'MOVE':
          final to = Uri.parse(request.headers.value('destination')!).path;
          files[to] = files.remove(path)!;
          response.statusCode = 201;
        default:
          response.statusCode = 405;
      }
      await response.close();
    });
    Future<void> run() => a.service.sync(
        account: scope,
        kind: kind,
        client: client,
        device: a.id,
        peers: [],
        onUploaded: () => a.uploads++,
        onApplied: () => a.applies++);
    await kind.enable(scope, true);
    await expectLater(run(), throwsA(isA<DioException>()));
    expect(puts, hasLength(1));
    expect(files, isEmpty);
    await kind.enable(scope, true);
    await run();
    expect(files.keys.single, endsWith('/A/reading-memories.json'));
    final text = utf8.decode(files.values.single);
    expect(text, contains('memo-A'));
    expect(text, isNot(contains('never-send')));
    await run();
    expect(puts, hasLength(2));
    expect(a.uploads, 1);
  });

  test(
      'large corrections survive restart without putting pages into a SQLite row',
      () async {
    const kind = ReadingData.corrections;
    final pdf = OcrStore('large', supportDirectory: a.data.support);
    final text = '校正内容' * 48000;
    for (var i = 1; i <= 4; i++) {
      await pdf.save(i, [OcrLine(text: '$i$text', box: Rect.zero)],
          corrected: true);
    }
    await a.sync(kind);
    expect(dav.files.values.single.length, greaterThan(2 * 1024 * 1024));
    await b.sync(kind);
    await b.meta.close();
    await b.sync(kind);
    expect(b.uploads, 1);
    expect(await b.service.pending(), isEmpty);
    final copy = OcrStore('large', supportDirectory: b.data.support);
    expect((await copy.read(4))!.lines.single.text == '4$text', isTrue);
  });

  test(
      'six separate documents merge pre-existing stores without copying activation, jobs or undo data',
      () async {
    await a.seed();
    await b.seed();
    await a.all();
    await b.all();
    await a.all();
    expect(dav.files, hasLength(12));
    expect(dav.files.values.map(utf8.decode).join(),
        isNot(contains('never-send')));
    for (final device in [a, b]) {
      device.use();
      for (final kind in ReadingData.values) {
        expect((await device.data.read(kind)).length, 2, reason: kind.name);
      }
      expect(CompanionCatalog.selectedRole!.name, 'role-${device.id}');
      expect(
          CompanionCatalog.items(skill: true)
              .where((e) => e.enabled)
              .single
              .name,
          'role-${device.id}');
      expect(PersonalMemory.all().where((e) => e.enabled).single.text,
          'memo-${device.id}');
      expect(TextReplacement.load().where((e) => e.enabled).single.find,
          'find-${device.id}');
      expect(
          TextReplacement.load()
              .singleWhere((e) => e.find == 'find-A')
              .appliesTo(readingDigest('md5:B')),
          isFalse);
      final ocr = OcrStore('file-B', supportDirectory: device.data.support);
      expect((await ocr.read(2))!.lines.single.text, 'correction-B');
      expect((await ocr.read(2))!.lines.single.box,
          const Rect.fromLTRB(.1, .2, .3, .4));
      expect(
          await OcrStore('other', supportDirectory: device.data.support)
              .read(2),
          isNull);
      expect((await device.service.pending()), isEmpty);
      final uploaded = device.uploads;
      await device.all();
      expect(device.uploads, uploaded);
      final backup = await Prefs().buildPrefsBackupMap();
      expect(
          backup.keys.where((k) => k.startsWith('localReadingSync.')), isEmpty);
    }
  });

  test(
      'parallel edits for all categories survive another sync and explicit review converges',
      () async {
    await a.seed();
    await a.all();
    await b.all();
    for (final kind in ReadingData.values) {
      final first = (await a.data.read(kind)).entries.single;
      String edit(String by) {
        final v = jsonDecode(first.value);
        switch (kind) {
          case ReadingData.roles:
          case ReadingData.skills:
            v['body'] = by;
          case ReadingData.memories:
            v['text'] = by;
          case ReadingData.replacements:
            v['replacement'] = by;
          case ReadingData.chapters:
            v['name'] = by;
          case ReadingData.corrections:
            v['lines'][0]['text'] = by;
        }
        return jsonEncode(v);
      }

      for (final device in [a, b]) {
        device.use();
        await device.data
            .apply(kind, {first.key: edit('from-${device.id}')}, () {});
      }
      await b.sync(kind);
      await a.sync(kind);
      await b.sync(kind);
      expect((await b.service.pending()).single.local, edit('from-B'));
      await a.sync(kind);
      final conflict = (await a.service.pending()).single;
      expect(conflict.local, edit('from-A'));
      expect(conflict.versions.heads.values.toSet(),
          {edit('from-A'), edit('from-B')});
      await a.service.resolve(conflict, edit('from-B'));
      await expectLater(a.service.resolve(conflict, edit('from-A')),
          throwsA(isA<ThoughtChangedDuringSync>()));
      dav.failUpload = true;
      await expectLater(a.sync(kind), throwsA(isA<SocketException>()));
      dav.failUpload = false;
      await a.sync(kind);
      await b.sync(kind);
      expect(await b.service.pending(), isEmpty);
      expect((await b.data.read(kind))[first.key], edit('from-B'));
    }
  });

  test(
      'offline delete versus edit is reviewable and stale writers cannot revive a chosen deletion',
      () async {
    const kind = ReadingData.memories;
    await a.seed();
    await a.sync(kind);
    await b.sync(kind);
    final stale = dav.files['anx/sync_v2/devices/B/reading-memories.json']!;
    await PersonalMemory.all().single.copyWith(text: 'late edit').save();
    a.use();
    await PersonalMemory.all().single.forget();
    dav.offline = true;
    await expectLater(a.sync(kind), throwsA(isA<SocketException>()));
    dav.offline = false;
    await b.sync(kind);
    await a.sync(kind);
    final conflict = (await a.service.pending()).single;
    expect(conflict.local, isNull);
    expect(PersonalMemory.all(), isEmpty);
    await a.service.resolve(conflict, null);
    await a.sync(kind);
    await b.sync(kind);
    expect(PersonalMemory.all(), isEmpty);
    dav.files['anx/sync_v2/devices/legacy/reading-memories.json'] = stale;
    await b.sync(kind);
    await a.sync(kind);
    expect(PersonalMemory.all(), isEmpty);
    expect(await a.service.pending(), isEmpty);
  });

  test(
      'disabled settings, account change and malformed input preserve local records',
      () async {
    const kind = ReadingData.memories;
    await a.seed();
    await a.sync(kind);
    final scope = ReadingData.account!;
    final files = Map.of(dav.files);
    await kind.enable(scope, false);
    await expectLater(a.sync(kind), throwsStateError);
    expect(PersonalMemory.all(), hasLength(1));
    expect(dav.files, files);
    await kind.enable(scope, true);
    dav.onRead = () => Prefs()
        .setSyncInfo(SyncProtocol.webdav, {...account, 'username': 'other'});
    await expectLater(a.sync(kind), throwsStateError);
    expect(ReadingData.enabled, isEmpty);
    expect(dav.files, files);
    dav.onRead = null;
    Prefs().setSyncInfo(SyncProtocol.webdav, account);
    expect(kind.allowed(scope), isTrue);
    dav.files['anx/sync_v2/devices/legacy/reading-memories.json'] =
        Uint8List.fromList(utf8.encode('{"version":2}'));
    await expectLater(a.sync(kind), throwsFormatException);
    expect(PersonalMemory.all().single.text, 'memo-A');
    expect(() => OcrStore.canonicalEdit('../secret/1', '{}'),
        throwsFormatException);
  });
}
