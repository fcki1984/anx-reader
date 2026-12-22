part of 'sync_v2_and_font_fix_test.dart';

void _settingsSourceCases(Directory Function() root,
    _FakeSyncV2WebdavClient Function() dav, ProviderContainer container) {
  late final prefs = Prefs();
  final devices = <String, SharedPreferences>{};
  final stores = <String, SyncMetaStore>{};
  final dbs = <String, Database>{};
  late _FakeSyncV2WebdavClient server;
  void use(String id) {
    prefs.prefs = devices[id]!;
  }

  Future<SyncV2RunResult> run(String id) async {
    use(id);
    return SyncV2Engine(metaStore: stores[id]!).runMetadataSync(
        client: server,
        localDb: dbs[id]!,
        options: SyncV2Options(
            preferenceAccess: PreferenceAccess.current(),
            syncGeneralSettings: prefs.syncGeneralSettings,
            syncAppearanceSettings: prefs.syncAppearanceSettings,
            syncAiApiKeys: prefs.syncAiApiKeys));
  }

  Future<void> ok(String id) async {
    final res = await run(id);
    expect(res.success, true,
        reason: '$id ${res.errorMessage} ${res.report.errors}');
  }

  Future<SettingsSourceView> preview(String id) {
    use(id);
    return SettingsSource.preview(server, stores[id]!);
  }

  Future<void> choose(String id, String? next,
      {Set<SourceGroup> paused = const {}, SettingsSourceView? shown}) async {
    use(id);
    await SettingsSource.choose(server, stores[id]!, shown ?? await preview(id),
        sourceId: next, paused: paused);
  }

  String path(String id) => 'anx/sync_v2/devices/$id/settings.json';
  Map<String, dynamic> remote(String id) =>
      jsonDecode(utf8.decode(server.files[path(id)]!));
  Future<void> edit(String id, String style) async {
    use(id);
    await prefs.prefs.setString('pageTurnStyle', style);
  }

  Future<void> legacy() async {
    final raw = remote('pc')
      ..remove('sourceCapable')
      ..remove('sourceGeneration');
    raw['entries'] = {
      'pageTurnStyle': {
        'hlc': '009000000000000-00ff-pc',
        'entry': {'type': 'string', 'value': 'scroll'}
      }
    };
    await server.writeBytes(
        path('pc'), Uint8List.fromList(utf8.encode(jsonEncode(raw))));
  }

  setUp(() async {
    server = dav();
    devices.clear();
    stores.clear();
    dbs.clear();
    for (final d in ['phone', 'pc', 'pad']) {
      SharedPreferences.setMockInitialValues({});
      await prefs.initPrefs();
      prefs.setSyncInfo(SyncProtocol.webdav, server.config);
      prefs.saveWebdavStatus(true);
      prefs.syncGeneralSettings = true;
      prefs.syncAppearanceSettings = true;
      devices[d] = prefs.prefs;
      stores[d] = SyncMetaStore(
          dbPathOverride: p.join(root().path, '$d.meta'),
          accountScope: prefs.syncAccountScope);
      await stores[d]!.setKv('device_id', d);
      await stores[d]!.setDeviceName('name-$d');
      dbs[d] = await _openTempAnxDb(p.join(root().path, '$d.db'));
      await _insertBookRow(dbs[d]!,
          title: 'Book', filePath: 'file/demo.epub', md5: 'shared');
    }
    await edit('phone', 'slide');
    await edit('pc', 'scroll');
    await edit('pad', 'none');
  });
  tearDown(() async {
    for (final db in dbs.values) {
      await db.close();
    }
    for (final store in stores.values) {
      await store.close();
    }
  });

  test('216 promotion during removal keeps the new source active', () async {
    await ok('phone');
    await ok('pc');
    final engine = SyncV2Engine(metaStore: stores['pc']!);
    server.beforePut = (path) async {
      if (path != RetiredDevices.path) return;
      server.beforePut = null;
      await choose('phone', 'phone');
      use('pc');
    };
    await expectLater(engine.setRetired(server, 'phone', remove: true),
        throwsA(isA<TransferSourceFirst>()));
    expect((await preview('pc')).sourceId, 'phone');
    expect(await RetiredDevices.cached(stores['pc']!), isEmpty);
    await ok('phone');
    await ok('pc');
  });

  test('216 removal during promotion prevents applying a retired source',
      () async {
    await ok('phone');
    await ok('pc');
    await edit('pc', 'scroll');
    final engine = SyncV2Engine(metaStore: stores['pc']!);
    server.beforePut = (path) async {
      if (path != SettingsSource.path) return;
      server.beforePut = null;
      use('pc');
      await engine.setRetired(server, 'phone', remove: true);
      use('phone');
    };
    await expectLater(choose('phone', 'phone'),
        throwsA(isA<SyncPreconditionFailedException>()));
    expect((await preview('pc')).sourceId, isNull);
    expect(await RetiredDevices.cached(stores['pc']!), contains('phone'));
    expect(prefs.prefs.get('pageTurnStyle'), 'scroll');
  });

  test('216 cannot remove owner or choose a removed device', () async {
    await ok('phone');
    await ok('pc');
    await choose('phone', 'phone');
    use('pc');
    final engine = SyncV2Engine(metaStore: stores['pc']!);
    await expectLater(engine.setRetired(server, 'phone', remove: true),
        throwsA(isA<TransferSourceFirst>()));
    await choose('pc', 'pc');
    await engine.setRetired(server, 'phone', remove: true);
    expect((await preview('pc')).devices.map((d) => d.id),
        isNot(contains('phone')));
    await expectLater(preview('phone'), throwsA(isA<DeviceRemoved>()));
    await engine.setRetired(server, 'phone', remove: false);
    await ok('phone');
  });

  test('216 paused settings stay private after release and promotion',
      () async {
    for (final id in devices.keys) {
      use(id);
      await PreferenceAccess.current()
          .setEnabled(PreferenceGroup.reading, true);
    }
    await choose('phone', 'phone');
    await ok('phone');
    await ok('pc');
    await PreferenceAccess.current().setFollow(PreferenceGroup.reading, false);
    await edit('pc', 'scroll');
    await devices['pc']!.setBool('useBookStyles', true);
    await choose('phone', null);
    await ok('pc');
    const remotePath = 'anx/sync_v2/devices/pc/preferences-reading.json';
    expect(server.files, isNot(contains(remotePath)));
    await ok('phone');
    expect(prefs.prefs.get('useBookStyles'), isNot(true));
    await choose('pc', 'pc');
    await ok('pc');
    expect(server.files, isNot(contains(remotePath)));
    await ok('phone');
    expect(prefs.prefs.getString('pageTurnStyle'), 'slide');
    await choose('pc', null);
    final resume = await preview('pc');
    resume.selectFollowing({...resume.followed, PreferenceGroup.reading});
    await choose('pc', null, shown: resume);
    await ok('pc');
    expect(server.files, contains(remotePath));
  });

  test('216 old permissions respect pause across ownership changes', () async {
    await choose('phone', 'phone');
    await choose('pc', 'phone', paused: {SourceGroup.appearance});
    await edit('pc', 'scroll');
    await choose('phone', null);
    await ok('pc');
    expect(remote('pc')['entries'], isNot(contains('pageTurnStyle')));
    expect(prefs.prefs.get('pageTurnStyle'), 'scroll');
    await choose('pc', 'pc', paused: {SourceGroup.appearance});
    await ok('pc');
    expect((await SettingsSource.read(server, stores['pc']!)).values,
        isNot(contains('pageTurnStyle')));
    await ok('phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
  });

  test(
      'new settings only in the full metadata engine, stale legacy snapshot and paused group',
      () async {
    for (final id in devices.keys) {
      use(id);
      prefs.syncGeneralSettings = false;
      prefs.syncAppearanceSettings = false;
      await PreferenceAccess.current()
          .setEnabled(PreferenceGroup.reading, true);
    }
    await ok('phone');
    await choose('phone', 'phone');
    await ok('phone');
    await ok('pc');
    expect(prefs.prefs.getString('pageTurnStyle'), 'slide');
    await PreferenceAccess.current().setFollow(PreferenceGroup.reading, false);
    await edit('pc', 'scroll');
    await ok('pc');
    await ok('phone');
    expect(prefs.prefs.getString('pageTurnStyle'), 'slide');
    expect(devices['pc']!.getString('pageTurnStyle'), 'scroll');
    await legacy();
    await ok('pad');
    expect(prefs.prefs.getString('pageTurnStyle'), 'slide');
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, false);
    prefs.syncAppearanceSettings = true;
    await edit('pad', 'none');
    await ok('pad');
    expect(prefs.prefs.getString('pageTurnStyle'), 'none');
  });

  test(
      'preview from new pad is read only, followers never relay managed values and library remains two-way',
      () async {
    use('phone');
    await prefs.prefs
        .setString('aiRoute_chat', '{"providerId":"primary","model":"small"}');
    await prefs.prefs.setString('aiConfig_openai', 'private-key');
    await prefs.prefs
        .setString('localChatScene.followUpRoute', 'private-route');
    await prefs.prefs.setDouble('ttsVolume', 0.125);
    await ok('phone');
    final shown = await preview('pad');
    expect(shown.devices.last.id, 'phone');
    expect(shown.devices.last.values.keys,
        unorderedEquals(['pageTurnStyle', 'aiRoute_chat']));
    expect(prefs.prefs.getString('pageTurnStyle'), 'none');
    await choose('pad', 'phone', shown: shown);
    expect(utf8.decode(server.files[SettingsSource.path]!),
        isNot(contains('private')));
    await ok('pc');
    await ok('pad');
    expect(devices['pc']!.get('pageTurnStyle'), 'slide');
    expect(devices['pad']!.get('pageTurnStyle'), 'slide');
    expect(remote('pad')['entries'], isEmpty);
    expect(remote('pc')['entries'], isEmpty);
    final ownerTag = server.etags[SettingsSource.path];
    await edit('pc', 'none');
    await dbs['pc']!.update('tb_books', {
      'reading_percentage': 0.42,
      'last_read_position': 'at-42',
      'update_time': '2030-01-01T10:00:00'
    });
    await dbs['pc']!.insert('tb_notes', {
      'book_id': 1,
      'content': 'anchor',
      'reader_note': 'office',
      'cfi': 'cfi',
      'chapter': 'chapter',
      'type': 'highlight',
      'color': '408675',
      'create_time': '2026-01-01T10:00:00',
      'update_time': '2026-01-01T10:00:00'
    });
    server.offline = true;
    expect((await run('pc')).success, false);
    server.offline = false;
    await ok('pc');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
    await legacy();
    await ok('pad');
    await ok('phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
    expect((await dbs['phone']!.query('tb_books')).single['last_read_position'],
        'at-42');
    expect((await dbs['phone']!.query('tb_notes')).single['reader_note'],
        'office');
    expect(server.etags[SettingsSource.path], ownerTag);
    await edit('phone', 'none');
    await ok('phone');
    await legacy();
    await ok('pad');
    expect(prefs.prefs.get('pageTurnStyle'), 'none');
  });

  test(
      'paused group survives restart, explicit model reset follows but missing values stay local',
      () async {
    use('phone');
    await prefs.prefs.setString('aiRoute_chat', '');
    await choose('phone', 'phone');
    use('pc');
    await prefs.prefs
        .setString('aiRoute_chat', '{"providerId":"other","model":"large"}');
    await prefs.prefs.setString('translateTo', 'de');
    await choose('pc', 'phone', paused: {SourceGroup.appearance});
    await stores['pc']!.close();
    final resumed = await run('pc');
    expect(resumed.success, isTrue);
    expect(resumed.report.sourceMissing, greaterThan(0));
    await resumed.report.save(stores['pc']!);
    expect((await SyncV2Report.load(stores['pc']!))!.sourceMissing,
        resumed.report.sourceMissing);
    expect(prefs.prefs.get('pageTurnStyle'), 'scroll');
    expect(prefs.prefs.get('aiRoute_chat'), '');
    expect(prefs.prefs.get('translateTo'), 'de');
    expect(remote('pc')['entries'], isEmpty);
    await choose('pc', 'phone');
    await ok('pc');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
    prefs.syncAppearanceSettings = false;
    await edit('pc', 'scroll');
    await ok('pc');
    expect(prefs.prefs.get('pageTurnStyle'), 'scroll');
    expect(remote('pc')['entries'], isEmpty);
  });

  test(
      'switch and release reject stale confirmation and never replay a previous epoch',
      () async {
    await choose('phone', 'phone');
    final stale = await preview('pc');
    await choose('pad', 'pad');
    await expectLater(choose('pc', 'pc', shown: stale),
        throwsA(isA<SyncPreconditionFailedException>()));
    await ok('phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'none');
    await ok('pc');
    await legacy();
    await choose('phone', null);
    await ok('phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'none');
    await edit('phone', 'slide');
    await ok('phone');
    await ok('pad');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
    await legacy();
    await ok('phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
  });

  test(
      'missing, corrupt, and stale candidate snapshots leave followers untouched',
      () async {
    await ok('phone');
    final view = await preview('pc');
    await edit('phone', 'none');
    await ok('phone');
    await expectLater(choose('pc', 'phone', shown: view),
        throwsA(isA<SyncPreconditionFailedException>()));
    expect(server.files, isNot(contains(SettingsSource.path)));
    await choose('phone', 'phone');
    await ok('pc');
    await edit('pc', 'slide');
    final original = server.files.remove(SettingsSource.path)!;
    for (final bytes in [
      null,
      Uint8List.fromList([1, 2]),
      Uint8List.fromList(
          utf8.encode(utf8.decode(original).replaceAll('none', 'scroll')))
    ]) {
      if (bytes != null) server.files[SettingsSource.path] = bytes;
      final r = await run('pc');
      expect(r.report.errors[SyncV2Module.settings], SyncFailure.data);
      expect(r.report.published, true);
      expect(prefs.prefs.get('pageTurnStyle'), 'slide');
      expect(remote('pc')['entries'], isEmpty);
    }
    server.files[SettingsSource.path] = original;
    await ok('pc');
    expect(prefs.prefs.get('pageTurnStyle'), 'none');
  });

  test(
      'manual save from the sync center starts following before the first full sync and rejects a different account',
      () async {
    await ok('phone');
    use('pad');
    SyncClientFactory.setClientForTesting(server);
    final sync = container.read(syncProvider.notifier);
    final shown = await sync.previewSettingsSource();
    await sync.saveSettingsSource(shown, sourceId: 'phone', paused: {});
    expect(await sync.settingsSourceName(), 'name-phone');
    expect(prefs.prefs.get('pageTurnStyle'), 'slide');
    final other = await sync.previewSettingsSource();
    prefs.setSyncInfo(
        SyncProtocol.webdav, {...server.config, 'username': 'other'});
    expect(await sync.settingsSourceName(), isNull);
    await expectLater(
        sync.saveSettingsSource(other, sourceId: null, paused: {}),
        throwsA(isA<SyncPreconditionFailedException>()));
    expect(server.files.containsKey(SettingsSource.path), true);
  });
}
