part of 'sync_v2_and_font_fix_test.dart';

void _notificationCases(Directory Function() root,
    _FakeSyncV2WebdavClient Function() client, ProviderContainer container) {
  final monitor = SyncChangeMonitor.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const connectivity = MethodChannel('dev.fluttercommunity.plus/connectivity');
  late _FakeSyncV2WebdavClient server;
  late Sync sync;
  late String device;
  late Prefs prefs;

  Future<void> run([SyncTrigger trigger = SyncTrigger.auto]) =>
      sync.syncData(SyncDirection.both, null, trigger: trigger);

  String payload(String file) =>
      utf8.decode(server.files['anx/sync_v2/devices/$device/$file.json']!);

  setUp(() async {
    prefs = Prefs();
    server = client();
    messenger.setMockMethodCallHandler(paths, (_) async => root().path);
    await DBHelper.close();
    await DBHelper().initDB();
    prefs.setSyncInfo(SyncProtocol.webdav, server.config);
    prefs.saveWebdavStatus(true);
    prefs.autoSync = true;
    prefs.syncV2Enabled = true;
    prefs.syncCalibreBridgeEnabled = false;
    prefs.syncCompletedToast = false;
    prefs.syncGeneralSettings = true;
    SyncClientFactory.setClientForTesting(server);
    sync = container.read(syncProvider.notifier);
    sync.resetSyncCoordinationForTesting();
    device = await sync.getLocalDeviceId();
    addTearDown(() async {
      monitor.resetForTesting();
      await sync.closeSyncV2StoreForTesting();
      messenger.setMockMethodCallHandler(paths, null);
      messenger.setMockMethodCallHandler(connectivity, null);
    });
  });

  test('ordinary settings and every reading group bypass cooldown on pause',
      () async {
    for (final kind in ReadingData.values) {
      await kind.enable(ReadingData.account!, true);
    }
    await run();
    expect(sync.lastSyncV2Result?.success, true, reason: sync.lastSyncError);
    expect(monitor.capture().hasChanges, false);

    Future<void> pause(SyncV2Module module) async {
      expect(shouldSyncOnPause(), true, reason: module.name);
      await run();
      expect(sync.lastSyncV2Result?.report.uploaded, contains(module),
          reason: sync.lastSyncError);
      expect(shouldSyncOnPause(), false, reason: module.name);
    }

    prefs.ttsRate = 1.25;
    await pause(SyncV2Module.settings);
    expect(payload('settings'), contains('"value":1.25'));
    await CompanionCatalog.save(
        skill: false, draft: (name: 'Reader', body: 'Role definition'));
    await pause(SyncV2Module.roles);
    await CompanionCatalog.save(
        skill: true, draft: (name: 'Study', body: 'Skill definition'));
    await pause(SyncV2Module.skills);
    prefs.chapterSplitCustomRules = [
      const ChapterSplitRule(
          id: 'ch1',
          name: 'Chapters',
          pattern: '^Volume',
          samples: ['Volume 1']),
    ];
    await pause(SyncV2Module.chapters);
    await TextReplacement.save(
        [const TextReplacement('old', 'new', book: null)]);
    await pause(SyncV2Module.replacements);
    final ocr = OcrStore('sample');
    await ocr.save(1, const [OcrLine(text: 'machine', box: Rect.zero)]);
    expect(monitor.capture().hasChanges, false);
    await ocr.save(1, const [OcrLine(text: 'corrected', box: Rect.zero)],
        corrected: true);
    await pause(SyncV2Module.corrections);
    expect(payload('reading-corrections'), contains('corrected'));
    expect(payload('reading-corrections'), isNot(contains('machine')));
    const memory = PersonalMemory('42', 'remember', [], true, null);
    await memory.save();
    await pause(SyncV2Module.memories);
    await memory.copyWith(enabled: false).save();
    await CompanionCatalog.items(skill: true).single.setEnabled(false);
    await TextReplacement.save([TextReplacement.load().single.toggle()]);
    prefs.ttsVolume = 0.123;
    expect(monitor.capture().hasChanges, false,
        reason: 'Local activation and volume should stay on this device');
    await memory.forget();
    await pause(SyncV2Module.memories);
  });

  test('new edits survive publication, failed groups and a manual retry',
      () async {
    await ReadingData.roles.enable(ReadingData.account!, true);
    await run();
    prefs.aiCustomSystemPrompt = 'first';
    await CompanionCatalog.save(
        skill: false, draft: (name: 'Role', body: 'draft'));
    server.failWrites.add('/reading-roles.json');
    server.onManifestWrite = () {
      server.onManifestWrite = null;
      prefs.aiCustomSystemPrompt = 'second';
    };
    await run();
    expect(payload('settings'), contains('first'));
    expect(payload('settings'), isNot(contains('second')));
    expect(sync.lastSyncV2Result?.report.failedModules, {SyncV2Module.roles});
    expect(monitor.capture().hasChanges, true);
    await run();
    expect(payload('settings'), contains('second'));
    expect(monitor.capture().hasChanges, true,
        reason: 'The failed role still needs an upload');
    final settings = server.etags['anx/sync_v2/devices/$device/settings.json'];
    server.failWrites.clear();
    await run(SyncTrigger.manual);
    expect(monitor.capture().hasChanges, false);
    expect(payload('reading-roles'), contains('draft'));
    expect(server.etags['anx/sync_v2/devices/$device/settings.json'], settings);
  });

  test('only Wi-Fi, disabled groups and offline restart retain allowed edits',
      () async {
    var network = 'wifi';
    messenger.setMockMethodCallHandler(connectivity, (_) async => [network]);
    prefs.onlySyncWhenWifi = true;
    await run();
    final initial = Map.of(server.etags);
    await CompanionCatalog.save(
        skill: false, draft: (name: 'Private', body: 'never-send'));
    prefs.annotationColor = '123456';
    expect(monitor.capture().hasChanges, false);
    prefs.aiCustomSystemPrompt = 'recover';
    network = 'mobile';
    await run();
    await run(SyncTrigger.manual);
    expect(server.etags, initial);
    expect(monitor.capture().hasChanges, true);
    network = 'wifi';
    prefs.autoSync = false;
    expect(shouldSyncOnPause(), false);
    await run();
    expect(server.etags, initial);
    prefs.autoSync = true;
    server.offline = true;
    await run();
    expect(sync.lastSyncError, isNotNull);
    expect(monitor.capture().hasChanges, true);
    await sync.closeSyncV2StoreForTesting();
    sync.resetSyncCoordinationForTesting();
    SyncDirtyTracker.instance.resetForTesting();
    SharedPreferences.setMockInitialValues({
      for (final k in prefs.prefs.getKeys()) k: prefs.prefs.get(k)!,
    });
    await prefs.initPrefs();
    server.offline = false;
    await run();
    expect(payload('settings'), contains('recover'));
    expect(payload('settings'), isNot(contains('123456')));
    expect(
        server.files.keys.any((k) => k.endsWith('reading-roles.json')), false);
    expect(monitor.capture().hasChanges, false);
  });
}
