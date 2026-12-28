import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/cloud_test_server.dart';

// Exercise the real OnlineTts transport and audio plugin. The simulated
// decoder identifies each clip by the final byte returned from loopback.
class _Decoder {
  final _messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final clips = <int>[];
  final rates = <double>[];
  late String _events;
  late int _source;

  Future<void> emit(String event) => _messenger.handlePlatformMessage(
      _events,
      const StandardMethodCodec()
          .encodeSuccessEnvelope({'event': 'audio.$event', 'value': true}),
      (_) {});

  _Decoder() {
    const channel = 'xyz.luan/audioplayers';
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final suffix in ['.global', '.global/events']) {
      _messenger.setMockMethodCallHandler(
          MethodChannel('$channel$suffix'), (_) async => null);
    }
    _messenger.setMockMethodCallHandler(const MethodChannel(channel),
        (call) async {
      switch (call.method) {
        case 'create':
          _events = '$channel/events/${call.arguments["playerId"]}';
          _messenger.setMockMethodCallHandler(
              MethodChannel(_events), (_) async => null);
        case 'setSourceBytes':
          _source = (call.arguments['bytes'] as Uint8List).last;
          await emit('onPrepared');
        case 'resume':
          clips.add(_source);
        case 'setPlaybackRate':
          rates.add(call.arguments['playbackRate']);
      }
      return null;
    });
  }

  Future<void> until(bool Function() done) async {
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (!done() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: 'clips $clips, rates $rates');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SharedPreferences.setMockInitialValues({});
  final prefs = Prefs();
  Future<void> reset() async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await prefs.initPrefs();
  }

  setUp(reset);
  tearDown(reset);

  test('local engines keep the device default and their normal rate setter',
      () {
    final system = TtsFactory().current;
    expect(system, isA<SystemTts>());
    expect(system.rate, .6);
    final local = OnlineTts(TtsService.azure);
    expect(local.backend, isNot(isA<CloudTtsProvider>()));
    expect(local.rate, .6);
    final controls = TtsHandler.forTesting(
        currentEngine: () => local, activate: (_) async => true);
    controls.rate = .9;
    expect(prefs.ttsRate, .9);
    expect(local.rate, .9);
    expect(system.rate, .9);
  });

  test(
      'web rate, native cloud synthesis and a reader slider share only the explicit narration preference',
      () async {
    final root = await Directory.systemTemp.createTemp('anx-cloud-rate-');
    addTearDown(() => root.delete(recursive: true));
    final startup = Stopwatch()..start();
    final (server, url) = await startCloudTestServer(root, 'cloud');
    addTearDown(() => stopCloudTestServer(server));
    stdout
        .writeln('Loopback service ready in ${startup.elapsedMilliseconds} ms');
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final sent = <Map>[];
    upstream.listen((req) async {
      expect(req.uri.path, anyOf('/v1/audio/speech', '/v1/chat/completions'));
      sent.add(jsonDecode(await utf8.decoder.bind(req).join()) as Map);
      req.response.headers.contentType = ContentType('audio', 'mpeg');
      req.response.add([73, 68, 51, sent.length]);
      await req.response.close();
    });
    Future<CloudLoginResult> login(String platform) =>
        CloudSyncClient.loginDevice(
            url: url,
            password: cloudTestPassword,
            deviceId: platform.padRight(36, '1'),
            deviceName: platform,
            platform: platform,
            useCertificateTrust: false);
    final web = await login('web');
    final phone = await login('android');
    final headers = {
      'Authorization': 'Bearer ${web.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': web.libraryId,
      'X-Anx-Generation': web.generation,
    };
    Future<void> configure(String model, String path) async {
      final config = await http.put(Uri.parse('$url/api/services/config'),
          headers: headers,
          body: jsonEncode({
            'tts': {
              'engine': 'openai',
              'baseUrl': 'http://127.0.0.1:${upstream.port}$path',
              'model': model,
              'voice': 'nova',
              'speed': 1.3,
              'apiKey': 'mock-only'
            }
          }));
      expect(config.statusCode, 200);
    }

    await configure('tts-1', '/v1');
    Future<void> webChange(num value) async {
      final result = await http.patch(
          Uri.parse('$url/api/preferences/narration'),
          headers: headers,
          body: jsonEncode({'ttsRate': value}));
      expect(result.statusCode, 200);
    }

    Future<Map> webRead() async {
      final result = await http.get(
          Uri.parse('$url/api/preferences/values/narration'),
          headers: headers);
      expect(result.statusCode, 200);
      final data = jsonDecode(result.body) as Map;
      expect(data['conflicts'], isEmpty);
      return data['values'] as Map;
    }

    await LibraryWorkspace.scheduleCloud(phone.config);
    LibraryWorkspace.simulateRestart();
    await prefs.initPrefs();
    final client = CloudSyncClient(
        baseUrl: phone.baseUrl,
        token: phone.token,
        deviceId: phone.deviceId,
        libraryId: phone.libraryId,
        generation: phone.generation,
        useCertificateTrust: false);
    addTearDown(client.close);
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final store = SyncMetaStore(
        dbPathOverride: '${root.path}/prefs.db',
        accountScope: LibraryWorkspace.scope);
    addTearDown(store.close);
    await store.setKv('device_id', phone.deviceId);
    final access = PreferenceAccess.current();
    for (final group
        in access.active.where((g) => g != PreferenceGroup.narration)) {
      await access.setEnabled(group, false);
    }
    Future<void> sync() async {
      await PreferenceSync(store, PreferenceAccess.current()).sync(
          client: client,
          clock: await store.loadClock(),
          device: phone.deviceId,
          database: db,
          onUploaded: () {},
          onApplied: () {},
          apply: (_, write) => write());
    }

    prefs.setTtsVoiceModel('system', 'device-only');
    await CloudServiceProfile.confirm(
        await CloudServiceProfile.preview(), {'tts'});
    expect(TtsFactory().current, isA<SystemTts>());
    await CloudTtsProvider.select('cloud');
    final engine = TtsFactory().current as OnlineTts;
    final controls = TtsHandler.forTesting(
        currentEngine: () => engine, activate: (_) async => true);
    expect(engine.rate, 1.3);
    expect(prefs.ttsRate, .6);
    expect(prefs.prefs.containsKey('ttsRate'), isFalse);
    engine.rate = 1.2;
    expect(engine.rate, 1.2);
    expect(prefs.prefs.containsKey('ttsRate'), isFalse);
    await sync();
    expect(await webRead(), isEmpty);
    expect(sent, isEmpty);
    stdout.writeln(
        'PASS no Web override: service 1.3, system 0.6, temporary engine 1.2, no preference written');

    await webChange(1.5);
    await sync();
    expect(prefs.ttsRate, 1.5);
    expect(TtsFactory().current, same(engine));
    expect(controls.rate, 1.5);
    final decoder = _Decoder();
    addTearDown(engine.dispose);
    await prefs.prefs.setInt('localReadingCache.audio', 0);
    const lines = [TtsSentence(text: 'one'), TtsSentence(text: 'two')];
    var cursor = 0;
    final book = Narration(
        owner: Object(),
        book: Book.mock(),
        chapter: () => 'synthetic',
        locate: () async => lines[cursor].text,
        next: () async => ++cursor < lines.length ? lines[cursor].text : '',
        previous: () async => '',
        clear: () {},
        highlight: (_) async {},
        collect: (count) async => lines.skip(cursor).take(count).toList());
    await engine.init(book.locate, book.next, book.previous, book: book);
    final playing = engine.speak();
    await decoder.until(() => decoder.clips.isNotEmpty && sent.length >= 2);
    expect(sent.map((e) => e['speed']), [1.5, 1.5]);
    expect(sent.map((e) => e['voice']), everyElement('nova'));
    expect(sent[decoder.clips.single - 1]['input'], 'one');
    stdout.writeln(
        'PASS Web 1.5 reaches the existing native player and the loopback speech provider');

    await webChange(1.1);
    await sync();
    await decoder.emit('onComplete');
    await decoder.until(() => decoder.clips.length == 2);
    expect(sent[decoder.clips.last - 1]['input'], 'two');
    expect(sent[decoder.clips.last - 1]['speed'], 1.1);
    await decoder.emit('onComplete');
    await playing.timeout(const Duration(seconds: 5));
    expect(decoder.rates, isEmpty);
    stdout.writeln(
        'PASS a synced edit replaces the old prefetched clip at the next sentence without double speed');

    controls.rate = 1.25;
    expect(engine.rate, 1.25);
    expect(OnlineTts().rate, 1.25);
    await sync();
    expect(await webRead(), {'ttsRate': 1.25});
    final audition = engine.speakSample('sample', 'ignored');
    await decoder.until(() => decoder.clips.length == 3);
    await decoder.emit('onComplete');
    await audition;
    expect(sent.last['speed'], 1.25);
    expect(decoder.rates, isEmpty);
    expect(prefs.ttsService, 'system');
    expect(prefs.getTtsVoiceModel('system'), 'device-only');
    expect(CloudServiceProfile.selected('tts')!['speed'], 1.3);
    stdout.writeln(
        'PASS native reader slider 1.25 survives engine recreation and returns to Web without changing service or device voice');

    await webChange(.6);
    await sync();
    expect(controls.rate, .6, reason: 'an explicit 0.6 is not a missing value');
    await CloudTtsProvider.select('system');
    controls.rate = 1.6;
    expect(prefs.ttsRate, .6,
        reason: 'a stale cloud player cannot write after switching');
    expect(TtsFactory().current, isA<SystemTts>());
    expect(sent, hasLength(4));
    stdout.writeln(
        'PASS explicit 0.6 wins, stale controls cannot change the active system engine');

    for (final (model, path) in [
      ('grok-voice-test', '/v1'),
      ('chat-audio', '/v1/chat/completions')
    ]) {
      await configure(model, path);
      await CloudServiceProfile.confirm(
          await CloudServiceProfile.preview(), {'tts'});
      await CloudTtsProvider.select('cloud');
      final voice = TtsFactory().current as OnlineTts;
      addTearDown(voice.dispose);
      expect(voice.rate, .6);
      final n = decoder.rates.length;
      final sample = voice.speakSample('player rate', null);
      await decoder.until(() => decoder.rates.length > n);
      expect(sent.last['model'], model);
      expect(sent.last.containsKey('speed'), isFalse);
      expect(decoder.rates.last, .6);
      await decoder.emit('onComplete');
      await sample;
      stdout.writeln(
          'PASS $model applies 0.6 at playback, no unsupported speed in the provider request');
    }
    // Both init-auth and serve start a fresh Dart CLI. Allow the same cold
    // start budget as cloud_service_server_test, retaining 5s decoder checks.
  }, timeout: const Timeout(Duration(minutes: 3)));
}
