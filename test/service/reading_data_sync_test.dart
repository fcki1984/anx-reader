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

String _edited(ReadingData kind, String raw, String by) {
  final v = jsonDecode(raw);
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

// Model a user saving another edit between reading the visible copy and
// committing a selection from an already-open review dialog.
class _EditAfterRead extends ReadingDataStore {
  _EditAfterRead(Future<Directory> Function() support, this.edit)
      : super(support: support);

  final Future<void> Function() edit;

  @override
  Future<Map<String, String>> read(ReadingData kind) async {
    final values = await super.read(kind);
    await edit();
    return values;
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

  Future<_Device> restart() async {
    await meta.close();
    SharedPreferences.setMockInitialValues({
      for (final key in prefs.getKeys()) key: prefs.get(key)!,
    });
    await Prefs().initPrefs();
    return _Device(id, root, client)
      ..prefs = Prefs().prefs
      ..uploads = uploads
      ..applies = applies;
  }

  Future<void> put(ReadingData kind, String key, String? raw) async {
    use();
    await data.apply(kind, {key: raw}, () {});
  }

  Future<ReadingConflict> conflict() async {
    use();
    return (await service.pending()).single;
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
      'pending names compare each local item, redact text and skip disabled groups',
      () async {
    await a.seed();
    for (final kind in ReadingData.values) {
      final item = (await a.service.localEdits(kind)).single;
      expect(item.removed, isFalse);
      expect(item.name, isNot(contains('instruction-A')));
      expect(item.name, isNot(contains('memo-A')));
      expect(item.name, isNot(contains('correction-A')));
      if (kind == ReadingData.corrections) expect(item.page, 2);
      if (kind == ReadingData.skills) expect(item.name, 'role-A');
      await a.sync(kind);
      expect(await a.service.localEdits(kind), isEmpty);
      final id = (await a.data.read(kind)).keys.single;
      await a.put(kind, id, null);
      final removed = (await a.service.localEdits(kind)).single;
      expect(removed.name, item.name);
      expect(removed.removed, isTrue);
      await kind.enable(ReadingData.account!, false);
      expect(await a.service.localEdits(kind), isEmpty);
    }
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
      String edit(String by) => _edited(kind, first.value, by);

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

  for (final kind in ReadingData.values) {
    group(kind.name, () {
      Future<void> expectConverged(String id, String? value) async {
        await a.sync(kind);
        await b.sync(kind);
        final before = (a.uploads, b.uploads, a.applies, b.applies);
        for (var round = 0; round < 2; round++) {
          for (final device in [a, b]) {
            await device.sync(kind);
            expect(await device.service.pending(), isEmpty);
            expect(
                await device.data.read(kind), value == null ? {} : {id: value});
          }
        }
        expect((a.uploads, b.uploads, a.applies, b.applies), before);
      }

      test('pre-existing versions survive restart and reject stale choices',
          () async {
        await a.seed();
        final entry = (await a.data.read(kind)).entries.single;
        final id = entry.key;
        String edit(String by) => _edited(kind, entry.value, by);
        await b.put(kind, id, edit('peer'));
        await a.sync(kind);
        await b.sync(kind);
        await a.sync(kind);
        a = await a.restart();
        b = await b.restart();
        expect((await b.conflict()).local, edit('peer'));
        final original = await a.conflict();
        expect(original.local, entry.value);
        expect(original.versions.heads.values.toSet(),
            {entry.value, edit('peer')});

        final raced = ReadingDataSync(a.meta,
            store: _EditAfterRead(
                a.data.support, () => a.put(kind, id, edit('new local'))));
        await expectLater(raced.resolve(original, edit('peer')),
            throwsA(isA<ThoughtChangedDuringSync>()));
        expect((await a.data.read(kind))[id], edit('new local'));
        await a.put(kind, id, entry.value);
        await expectLater(raced.resolve(original, original.local),
            throwsA(isA<ThoughtChangedDuringSync>()));
        await expectLater(a.service.resolve(original, edit('peer')),
            throwsA(isA<ThoughtChangedDuringSync>()));
        await a.sync(kind);
        final updated = await a.conflict();
        expect(updated.versions.heads.values.toSet(),
            {edit('new local'), edit('peer')});

        await b.put(kind, id, edit('new peer'));
        await b.sync(kind);
        await a.sync(kind);
        await expectLater(a.service.resolve(updated, edit('peer')),
            throwsA(isA<ThoughtChangedDuringSync>()));
        final latest = await a.conflict();
        expect(latest.local, edit('new local'));
        expect(latest.versions.heads.values.toSet(),
            {edit('new local'), edit('new peer')});
        await a.service.resolve(latest, edit('new peer'));
        await expectConverged(id, edit('new peer'));
      });

      test('a choice cannot discard a peer edit still offline at review time',
          () async {
        await a.seed();
        final entry = (await a.data.read(kind)).entries.single;
        final id = entry.key;
        String edit(String by) => _edited(kind, entry.value, by);
        await a.sync(kind);
        await b.sync(kind);
        await a.put(kind, id, edit('local'));
        await b.put(kind, id, edit('peer'));
        await a.sync(kind);
        await b.sync(kind);
        await a.sync(kind);
        final conflict = await a.conflict();
        await b.put(kind, id, edit('new peer'));
        a.use();
        await a.service.resolve(conflict, edit('peer'));
        await a.sync(kind);
        await b.sync(kind);
        expect((await b.conflict()).local, edit('new peer'));
        await a.sync(kind);
        final latest = await a.conflict();
        expect(latest.versions.heads.values.toSet(),
            {edit('peer'), edit('new peer')});
        await a.service.resolve(latest, edit('new peer'));
        await expectConverged(id, edit('new peer'));
      });

      for (final remove in [true, false]) {
        test(
            'offline delete versus edit, keep ${remove ? 'deletion' : 'edit'} after retry',
            () async {
          await a.seed();
          final entry = (await a.data.read(kind)).entries.single;
          final id = entry.key;
          final edit = _edited(kind, entry.value, 'late edit');
          await a.sync(kind);
          await b.sync(kind);
          final path = 'reading-${kind.name}.json';
          final stale = dav.files['anx/sync_v2/devices/B/$path']!;
          await b.put(kind, id, edit);
          await a.put(kind, id, null);
          dav.offline = true;
          await expectLater(a.sync(kind), throwsA(isA<SocketException>()));
          dav.offline = false;
          await b.sync(kind);
          await a.sync(kind);
          await b.sync(kind);
          a = await a.restart();
          b = await b.restart();
          final peer = await b.conflict();
          expect(peer.local, edit);
          final conflict = await a.conflict();
          expect(conflict.local, isNull);
          expect(conflict.versions.heads.values.toSet(), {null, edit});
          expect(conflict.versions.conflict, peer.versions.conflict);
          expect(await a.data.read(kind), isEmpty);
          final selected = remove ? null : edit;
          await a.service.resolve(conflict, selected);
          dav.failUpload = true;
          await expectLater(a.sync(kind), throwsA(isA<SocketException>()));
          a = await a.restart();
          expect(await a.service.pending(), isEmpty);
          dav.failUpload = false;
          dav.files['anx/sync_v2/devices/legacy/$path'] = stale;
          await expectConverged(id, selected);
        });
      }
    });
  }

  for (final kind in [
    ReadingData.roles,
    ReadingData.skills,
    ReadingData.memories,
  ]) {
    test('${kind.name} rechecks the next record after each asynchronous write',
        () async {
      await a.seed();
      final entry = (await a.data.read(kind)).entries.single;
      String edit(String by) => _edited(kind, entry.value, by);
      const other = '42';
      await a.put(kind, other, edit('second'));
      final original = await a.data.read(kind);
      final editDuringWrite =
          Future.microtask(() => a.put(kind, other, edit('new local')));
      await expectLater(
          a.data.apply(
              kind,
              {entry.key: edit('first from peer'), other: edit('old peer')},
              () {},
              expected: original),
          throwsA(isA<ThoughtChangedDuringSync>()));
      await editDuringWrite;
      expect(await a.data.read(kind),
          {entry.key: edit('first from peer'), other: edit('new local')});
    });
  }

  test('OCR checks authorization before replacing or removing a correction',
      () async {
    const kind = ReadingData.corrections;
    final revision = OcrStore.editRevision.value;
    await a.seed();
    expect(OcrStore.editRevision.value, revision + 1);
    final original = (await a.data.read(kind)).entries.single;
    final next = _edited(kind, original.value, 'next');
    for (final value in [next, null]) {
      await expectLater(
          OcrStore.applyEdit(original.key, value, support: a.data.support,
              checkCurrent: (current) {
            expect(current, original.value);
            throw StateError('Account changed while staging a correction');
          }),
          throwsStateError);
      expect((await a.data.read(kind))[original.key], original.value);
      expect(
          await a.root
              .list(recursive: true)
              .where((file) => file.path.endsWith('.tmp'))
              .isEmpty,
          isTrue);
    }
    await a.put(kind, original.key, next);
    expect((await a.data.read(kind))[original.key], next);
    expect(OcrStore.editRevision.value, revision + 1);
  });

  test(
      'account changes isolate all six reviews and password changes retain them',
      () async {
    await a.seed();
    for (final kind in ReadingData.values) {
      a.use();
      final entry = (await a.data.read(kind)).entries.single;
      await b.put(kind, entry.key, _edited(kind, entry.value, 'other'));
    }
    await a.all();
    await b.all();
    await a.all();
    final pending = await a.service.pending();
    expect(pending.map((item) => item.kind), ReadingData.values);
    final oldStore = SyncMetaStore(
        dbPathOverride: '${a.root.path}/db.sqlite',
        accountScope: ReadingData.account);
    addTearDown(oldStore.close);
    final oldSession = ReadingDataSync(oldStore, store: a.data);
    expect(await oldSession.pending(), hasLength(6));

    Prefs().setSyncInfo(SyncProtocol.webdav, {...account, 'username': 'other'});
    expect(ReadingData.enabled, isEmpty);
    for (final kind in ReadingData.values) {
      await kind.enable(ReadingData.account!, true);
    }
    a = await a.restart();
    expect(await a.service.pending(), isEmpty);
    await expectLater(oldSession.pending(), throwsStateError);
    for (final conflict in pending) {
      await expectLater(
          a.service.resolve(conflict, conflict.local), throwsStateError);
    }
    Prefs()
        .setSyncInfo(SyncProtocol.webdav, {...account, 'password': 'changed'});
    expect(ReadingData.enabled, ReadingData.values.toSet());
    expect(await oldSession.pending(), hasLength(6));
    expect((await a.service.pending()).map((item) => item.versions.conflict),
        pending.map((item) => item.versions.conflict));
    for (final conflict in pending) {
      await a.service.resolve(conflict, conflict.local);
    }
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
