import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/settings_webdav.dart';
import '../support/source_webdav_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late final p = Prefs();
  final devices = <String, SharedPreferences>{};
  final stores = <String, SyncMetaStore>{};
  late SettingsWebDav remote;
  late Database db;
  late String device;
  WebdavClient? http;
  int puts = 0;
  void select(String id) {
    device = id;
    p.prefs = devices[id]!;
  }

  PreferenceAccess access() => PreferenceAccess.current();
  PreferenceSync service() => PreferenceSync(stores[device]!, access());
  Future<List<PreferenceIssue>> issues() =>
      service().pending(database: () async => db, guard: (apply) => apply());
  Future<void> enable(PreferenceGroup g, {bool value = true}) =>
      access().setEnabled(g, value);
  Future<void> run(String id, {bool legacy = true}) async {
    select(id);
    final store = stores[device]!;
    final clock = await store.loadClock();
    final peers = devices.keys.where((v) => v != id).toList();
    final client = http ?? remote;
    if (legacy) {
      await SyncOptionalModules.syncSettings(
          client: client,
          metaStore: store,
          clock: clock,
          localDeviceId: id,
          remoteDeviceIds: peers,
          syncGeneral: p.syncGeneralSettings,
          syncApiKeys: p.syncAiApiKeys,
          syncAppearance: p.syncAppearanceSettings,
          access: access());
    }
    await service().sync(
        client: client,
        clock: clock,
        device: id,
        peers: peers,
        database: db,
        onUploaded: () => puts++,
        onApplied: () {},
        apply: (_, write) => write());
  }

  String search(String host, String key) => jsonEncode(
      {'url': 'https://$host.invalid/search', 'apiKey': key, 'enabled': true});
  Map searchData() => jsonDecode(p.prefs.getString('localTavily')!);
  String payload() => remote.files.values.map(utf8.decode).join();
  setUp(() async {
    remote = SettingsWebDav();
    puts = 0;
    http = null;
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    final dir = await Directory.systemTemp.createTemp('pref-213');
    for (final id in ['a', 'b', 'c']) {
      SharedPreferences.setMockInitialValues({});
      await p.initPrefs();
      p.setSyncInfo(SyncProtocol.webdav, {
        'url': 'https://reader.invalid/dav',
        'username': 'reader',
        'password': 'fake'
      });
      p.saveWebdavStatus(true);
      devices[id] = p.prefs;
      stores[id] = SyncMetaStore(
          dbPathOverride: '${dir.path}/$id.db',
          accountScope: p.syncAccountScope);
      await stores[id]!.setKv('device_id', id);
      await stores[id]!.setDeviceName('reader-$id');
    }
    select('a');
    addTearDown(() async {
      for (final store in stores.values) {
        await store.close();
      }
      await db.close();
      await dir.delete(recursive: true);
      devices.clear();
      stores.clear();
    });
  });
  const s = PreferenceGroup.search;
  const n = PreferenceGroup.narration;
  test(
      'search alone, no disclosure or enabling, first-sync conflict, choose then converge across three devices',
      () async {
    await enable(s);
    await p.prefs.setString('localTavily', search('one', 'fake-one'));
    await p.prefs.setString('onlineTtsConfig_openai', '{"key":"fake-tts"}');
    await run('a');
    expect(payload(), isNot(contains('fake-')));
    select('b');
    await enable(s);
    await p.prefs.setString('localTavily', search('two', 'fake-two'));
    await run('b');
    expect(searchData()['apiKey'], 'fake-two');
    final conflict = (await issues()).single;
    expect(conflict.options.join(), isNot(contains('fake-')));
    await conflict
        .resolve(conflict.options.indexWhere((v) => v.contains('one.invalid')));
    expect(searchData(),
        {'url': 'https://one.invalid/search', 'enabled': false, 'apiKey': ''});
    await run('b');
    await run('a');
    expect(await issues(), isEmpty);
    expect(searchData()['apiKey'], 'fake-one');
    expect(searchData()['enabled'], isTrue);
    select('c');
    await enable(s);
    await run('c');
    expect(searchData()['enabled'], isFalse);
    expect(searchData()['apiKey'], '');
    expect(payload(), isNot(contains('fake-')));
    final count = puts;
    await run('a');
    await run('b');
    await run('c');
    expect(puts, count);
    await p.prefs.setString('localTavily', search('two', ''));
    await run('c');
    await run('b');
    expect(searchData()['apiKey'], 'fake-two');
  });
  test('a redacted relay cannot hide an authorized key at the same revision',
      () async {
    await enable(s);
    await access().setIncludeServiceKeys(true);
    await p.prefs.setString('localTavily', search('first', 'fake-original'));
    await run('a');
    select('b');
    await enable(s);
    await run('b');
    expect(searchData()['apiKey'], '');
    select('c');
    await enable(s);
    await access().setIncludeServiceKeys(true);
    await run('c');
    expect(searchData()['apiKey'], 'fake-original');
    await run('a');
    await run('b');
    await access().setIncludeServiceKeys(true);
    await run('b');
    expect(searchData()['apiKey'], 'fake-original');
    await access().setIncludeServiceKeys(false);
    await run('b');
    expect(searchData()['apiKey'], 'fake-original');
    expect(
        utf8.decode(remote.files.entries
            .singleWhere((e) => e.key.endsWith('/b/preferences-search.json'))
            .value),
        isNot(contains('fake-original')));
    await run('a');
    await run('c');
    expect(searchData()['apiKey'], 'fake-original');
    expect(await issues(), isEmpty);
    await stores['c']!.resetSyncState();
    final count = puts;
    await run('c');
    expect(puts, greaterThan(count));
  });

  test('granting key transfer with a different local key keeps both for review',
      () async {
    await enable(s);
    await access().setIncludeServiceKeys(true);
    await p.prefs.setString('localTavily', search('one', 'fake-first'));
    await run('a');
    select('b');
    await enable(s);
    await run('b');
    await p.prefs.setString('localTavily', search('one', 'fake-second'));
    await run('b');
    await access().setIncludeServiceKeys(true);
    await run('b');
    expect(searchData()['apiKey'], 'fake-second');
    final conflict = (await issues()).single;
    expect(conflict.options, hasLength(2));
    await conflict
        .resolve(conflict.options.indexWhere((v) => v.contains('reader-a')));
    expect(searchData()['apiKey'], 'fake-first');
  });

  test(
      'only selected keys, interrupted upload stays retryable, explicit off blocks older writers',
      () async {
    await enable(n);
    await access().setIncludeServiceKeys(true);
    p.syncGeneralSettings = true;
    await p.prefs.setString('localTavily', search('one', 'fake-search'));
    await p.prefs.setString('onlineTtsConfig_openai',
        jsonEncode({'key': 'fake-audio', 'url': 'https://one.invalid/v1'}));
    await p.prefs.setDouble('ttsRate', 1.2);
    remote.failUpload = true;
    await expectLater(run('a', legacy: false), throwsA(isA<SocketException>()));
    final retry = (await issues()).single;
    expect(retry.group, n);
    expect(retry.failed, isTrue);
    remote.failUpload = false;
    await run('a');
    expect(await issues(), isEmpty);
    expect(payload(), contains('fake-audio'));
    expect(payload(), isNot(contains('fake-search')));
    expect(remote.payload('a'), isNot(contains('ttsRate')));
    select('b');
    await enable(n);
    await run('b');
    expect(p.prefs.getDouble('ttsRate'), 1.2);
    expect(p.prefs.getString('onlineTtsConfig_openai'),
        isNot(contains('fake-audio')));
    await enable(n, value: false);
    p.syncGeneralSettings = true;
    select('c');
    p.syncGeneralSettings = true;
    await p.prefs.setDouble('ttsRate', 0.8);
    await run('c');
    await run('b');
    expect(p.prefs.getDouble('ttsRate'), 1.2);
    expect(remote.payload('b'), isNot(contains('ttsRate')));
    p.setSyncInfo(SyncProtocol.webdav, {
      'url': 'https://other.invalid/dav',
      'username': 'other',
      'password': 'fake'
    });
    expect(access().active, isEmpty);
    expect(access().includeServiceKeys, isFalse);
  });
  test('upgrade keeps only legacy fields until explicitly expanding each group',
      () async {
    p.syncGeneralSettings = true;
    p.syncAppearanceSettings = true;
    final before = access();
    expect(before.active, isEmpty);
    expect(before.includeServiceKeys, isFalse);
    const inherited = {
      n,
      PreferenceGroup.translation,
      PreferenceGroup.reading,
      PreferenceGroup.shelf,
      PreferenceGroup.ai
    };
    expect(PreferenceGroup.values.where(before.inherited),
        unorderedEquals(inherited));
    await p.prefs.setString('ttsService', 'openai');
    await p.prefs.setDouble('ttsRate', 1.25);
    await p.prefs.setString(
        'onlineTtsConfig_openai',
        jsonEncode({
          'url': 'https://audio.example/v1',
          'key': 'fake-private-key',
          'voice': 'alloy'
        }));
    await p.prefs.setString('localTavily', search('search', 'fake-search-key'));
    await p.prefs.setString('translateTo', 'zh-CN');
    await p.prefs.setString('translationRequirements', 'private requirement');
    await p.prefs.setString('pageTurnStyle', 'scroll');
    await p.prefs.setBool('swapPageTurnArea', true);
    await p.prefs.setBool('bookshelfListView', true);
    await p.prefs.setString('sortField', 'title');
    await p.prefs.setString('aiCustomSystemPrompt', 'old custom prompt');
    await p.prefs.setString('aiPrompt_unrelated', 'unrelated prompt');
    await p.prefs.setInt('comicDefaultWidth', 84);
    await p.prefs.setString('notesLayout', 'journal');
    await run('a');
    Map entries() => jsonDecode(remote.payload('a'))['entries'] as Map;
    const original = [
      'ttsService',
      'ttsRate',
      'translateTo',
      'pageTurnStyle',
      'bookshelfListView',
      'aiCustomSystemPrompt'
    ];
    expect(entries().keys, containsAll(original));
    for (final value in [
      'audio.example',
      'search.invalid',
      'fake-',
      'unrelated prompt',
      'private requirement',
      'swapPageTurnArea',
      'sortField',
      'comicDefaultWidth',
      'notesLayout'
    ]) {
      expect(payload(), isNot(contains(value)), reason: value);
    }
    for (final group in inherited) {
      await enable(group);
    }
    await run('a');
    for (final key in original) {
      expect(entries().containsKey(key), isFalse, reason: key);
    }
    for (final key in [
      'audio.example',
      'private requirement',
      'swapPageTurnArea',
      'sortField'
    ]) {
      expect(payload(), contains(key), reason: key);
    }
    expect(payload(), isNot(contains('fake-')));
    expect(payload(), isNot(contains('search.invalid')));
    for (final group in inherited) {
      await enable(group, value: false);
    }
    select('c');
    p.syncGeneralSettings = true;
    p.syncAppearanceSettings = true;
    await p.prefs.setDouble('ttsRate', 0.5);
    await p.prefs.setString('translateTo', 'en');
    await p.prefs.setString('pageTurnStyle', 'slide');
    await p.prefs.setBool('bookshelfListView', false);
    await p.prefs.setString('aiCustomSystemPrompt', 'other prompt');
    await run('c');
    await run('a');
    expect(p.prefs.getDouble('ttsRate'), 1.25);
    expect(p.prefs.getString('translateTo'), 'zh-CN');
    expect(p.prefs.getString('pageTurnStyle'), 'scroll');
    expect(p.prefs.getBool('bookshelfListView'), isTrue);
    expect(p.prefs.getString('aiCustomSystemPrompt'), 'old custom prompt');
    expect(access().active, isEmpty);
    expect(PreferenceGroup.values.where(access().inherited), isEmpty);
  });
  const fields = {
    PreferenceGroup.translation: ('translateTo', 'zh-CN'),
    PreferenceGroup.reading: ('useBookStyles', true),
    PreferenceGroup.shelf: ('sortField', 'title'),
    PreferenceGroup.notes: ('notesLayout', 'journal'),
    PreferenceGroup.comicPdf: ('comicDefaultWidth', 83),
    PreferenceGroup.ai: ('aiCustomSystemPrompt', 'local preference'),
  };
  for (final g in fields.keys) {
    test(
        'only ${g.name} when legacy permissions are off, two round trips and reset',
        () async {
      await enable(g);
      for (final (key, v) in fields.values) {
        switch (v) {
          case String s:
            await p.prefs.setString(key, s);
          case int i:
            await p.prefs.setInt(key, i);
          case bool b:
            await p.prefs.setBool(key, b);
        }
      }
      await run('a');
      select('b');
      await enable(g);
      await run('b');
      for (final entry in fields.entries) {
        final (key, value) = entry.value;
        expect(p.prefs.get(key), entry.key == g ? value : null);
      }
      await run('a');
      await run('b');
      expect(await issues(), isEmpty);
      final key = fields[g]!.$1;
      await p.prefs.remove(key);
      await run('b');
      await run('a');
      expect(p.prefs.get(key), isNull);
    });
  }
  test(
      'book settings match the file, never the title or database row, including a reset',
      () async {
    const group = PreferenceGroup.books;
    final path = documentPath;
    final dir = await Directory.systemTemp.createTemp('pref-213-library');
    documentPath = dir.path;
    addTearDown(() async {
      documentPath = path;
      await dir.delete(recursive: true);
    });
    await Directory(getBasePath('file')).create();
    await db.execute(
        'CREATE TABLE tb_books (id INTEGER PRIMARY KEY, title TEXT, file_path TEXT, file_md5 TEXT, is_deleted INTEGER)');
    Future<void> edition(int row, String content) async {
      await db.delete('tb_books');
      final file = 'file/$row.pdf';
      await File(getBasePath(file)).writeAsString(content);
      await db.insert('tb_books', {
        'id': row,
        'title': 'Same title',
        'file_path': file,
        'file_md5': md5.convert(utf8.encode(content)).toString(),
        'is_deleted': 0
      });
    }

    await enable(group);
    await edition(7, 'first');
    p.savePdfConfigForBook(7, const PdfConfig(reflowFontSize: 28));
    await run('a');
    select('b');
    await enable(group);
    p.pdfConfig = const PdfConfig(reflowFontSize: 18);
    await edition(7, 'second');
    await run('b');
    expect((await issues()).single.group, group);
    expect(p.hasCustomPdfConfigForBook(7), isFalse);
    await edition(9, 'first');
    await run('b');
    expect(await issues(), isEmpty);
    expect(p.pdfConfigForBook(9).reflowFontSize, 28);
    expect(p.hasCustomPdfConfigForBook(7), isFalse);
    expect(p.pdfConfig.reflowFontSize, 18);
    p.resetPdfConfigForBook(9);
    await run('b');
    await edition(7, 'first');
    await run('a');
    expect(p.hasCustomPdfConfigForBook(7), isFalse);
    expect(payload(), isNot(contains('Same title')));
  });

  test(
      'offline deletion and edit both survive restart, stale choice cannot overwrite a third edit',
      () async {
    const g = PreferenceGroup.notes;
    await enable(g);
    await p.prefs.setInt('excerptShareColorIndex', 3);
    await run('a');
    select('b');
    await enable(g);
    await run('b');
    await p.prefs.remove('excerptShareColorIndex');
    select('a');
    await p.prefs.setInt('excerptShareColorIndex', 4);
    await run('a');
    await run('b');
    await stores['b']!.close();
    final item = (await issues()).single;
    expect(item.options.length, 2);
    await p.prefs.setInt('excerptShareColorIndex', 5);
    await expectLater(item.resolve(0), throwsStateError);
    await run('b');
    final newer = (await issues()).single;
    await newer.resolve(newer.options.indexWhere((v) => v.endsWith('5')));
    await run('b');
    await run('a');
    expect(p.prefs.getInt('excerptShareColorIndex'), 5);
    expect(await issues(), isEmpty);
  });
  test(
      'two devices update same provider, preserve both, clear credentials without replaying older files',
      () async {
    Future<void> connection(String key) async {
      p.syncGeneralSettings = true;
      p.syncAiApiKeys = true;
      await p.prefs.setString(
          'aiProviders',
          jsonEncode([
            {
              'id': 'p',
              'title': 'Example',
              'protocol': 'openai',
              'url': 'https://one.invalid/v1',
              'model': 'old',
              'models': ['old', 'second'],
              'apiKeys': [
                if (key.isNotEmpty) {'key': key, 'id': 'id'}
              ]
            }
          ]));
    }

    await connection('fake-a');
    await run('a');
    select('b');
    await connection('fake-b');
    await run('b');
    final pending = (await issues()).single;
    expect(pending.options.join(), isNot(contains('fake-')));
    await pending
        .resolve(pending.options.indexWhere((v) => v.contains('reader-a')));
    await run('b');
    expect(p.prefs.getString('aiProviders'), contains('fake-a'));
    await run('a');
    await connection('');
    await run('a');
    await run('b');
    expect(p.prefs.getString('aiProviders'), isNot(contains('fake-a')));
    expect(remote.payload('a'), isNot(contains('apiKeys')));
    expect(await issues(), isEmpty);
  });
  test(
      'a pinned source remains authoritative with general and appearance both off, pause and resume',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final dav = await SourceWebDavServer.start();
    addTearDown(dav.close);
    final client =
        http = WebdavClient(url: dav.url, username: 'local', password: 'fake');
    addTearDown(client.close);
    for (final id in devices.keys) {
      await client.mkdirAll('anx/sync_v2/devices/$id');
      select(id);
      await enable(n);
    }
    select('a');
    await p.prefs.setDouble('ttsRate', 1.1);
    final store = stores['a']!;
    final shown = await SettingsSource.preview(client, store);
    await SettingsSource.choose(client, store, shown,
        sourceId: 'a', paused: {});
    await run('a');
    await run('b');
    expect(p.prefs.getDouble('ttsRate'), 1.1);
    await p.prefs.setDouble('ttsRate', 1.9);
    await run('b');
    await run('c');
    expect(p.prefs.getDouble('ttsRate'), 1.1);
    expect(
        dav.files.keys
            .any((path) => path.endsWith('b/preferences-narration.json')),
        isFalse);
    select('b');
    await access().setFollow(n, false);
    await p.prefs.setDouble('ttsRate', 0.8);
    await run('b');
    expect(p.prefs.getDouble('ttsRate'), 0.8);
    await access().setFollow(n, true);
    await run('b');
    expect(p.prefs.getDouble('ttsRate'), 1.1);
  });
}
