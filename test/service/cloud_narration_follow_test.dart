import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SharedPreferences.setMockInitialValues({});
  final prefs = Prefs();
  final sent = <Map>[];
  final arrived = Completer<void>();
  final release = Completer<void>();
  late Directory root;
  late String url, voiceUrl;
  late Map<String, String> headers;
  late Map<String, dynamic> auth;
  late Map<String, dynamic> config;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('anx-tts-choice-');
    addTearDown(() => root.delete(recursive: true));
    final (server, address) = await startCloudTestServer(root, 'cloud');
    url = address;
    addTearDown(() => stopCloudTestServer(server));
    final voices = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => voices.close(force: true));
    voiceUrl = 'http://127.0.0.1:${voices.port}/v1';
    voices.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      sent.add(body);
      if (body['input'] == 'delayed speech') {
        arrived.complete();
        await release.future;
      }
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
    auth = (await login('android')).config;
    headers = {
      'Authorization': 'Bearer ${web.token}',
      'Content-Type': 'application/json',
      'X-Anx-Library': web.libraryId,
      'X-Anx-Generation': web.generation,
    };
  });

  Future<void> put(Map<String, dynamic> patch) async {
    final response = await http.put(Uri.parse('$url/api/services/config'),
        headers: headers, body: jsonEncode(patch));
    expect(response.statusCode, 200);
  }

  Future<void> edit(Map<String, dynamic> patch) async {
    config.addAll(patch);
    await put({'tts': config});
  }

  Future<Set<String>> sync() =>
      CloudServiceProfile.reconcile(enabled: {'tts'}, current: () => true);

  Future<void> open(Map<String, dynamic> library) async {
    await LibraryWorkspace.scheduleCloud(library);
    LibraryWorkspace.simulateRestart();
    await prefs.initPrefs();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await open(auth);
    sent.clear();
    config = {
      'engine': 'openai',
      'baseUrl': voiceUrl,
      'model': 'tts-1',
      'voice': 'nova',
      'speed': 1.2,
      'apiKey': 'only-at-proxy',
      'instructions': 'fixture direction A',
    };
    await edit({});
    expect(await sync(), {'tts'});
    expect(TtsFactory().current, isA<SystemTts>());
    expect(sent, isEmpty);
  });

  tearDown(() async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await prefs.initPrefs();
  });

  test(
      'cloud remains chosen after voice and speed edits, but old jobs cannot send',
      () async {
    await CloudTtsProvider.select('cloud');
    final before = CloudTtsProvider();
    await edit({'voice': 'echo'});
    expect(await sync(), {'tts'});
    expect(CloudTtsProvider.currentId, 'cloud');
    expect(before.current, isFalse);
    await expectLater(() => before.speak('old', null, 1, 1),
        throwsA(isA<CloudServiceException>()));
    expect(sent, isEmpty);
    expect(CloudTtsProvider().getSelectedVoice(), 'echo');
    await edit({'speed': 1.6});
    expect(await sync(), {'tts'});
    await open(auth);
    expect((TtsFactory().current as OnlineTts).rate, 1.6);
    expect(prefs.explicitTtsRate, isNull);
    expect(prefs.ttsService, 'system');
    expect(sent, isEmpty);
  });

  test('system override survives a cloud edit over an online local engine',
      () async {
    prefs.ttsService = 'azure';
    expect(CloudTtsProvider.currentId, 'system',
        reason: 'a device provider cannot authorize the cloud proxy');
    await CloudTtsProvider.select('system');
    await edit({'voice': 'echo'});
    await sync();
    expect(CloudTtsProvider.currentId, 'system');
    expect(prefs.ttsService, 'azure');
    await CloudServiceProfile.disable('tts');
    expect(CloudTtsProvider.currentId, 'azure');
    expect(sent, isEmpty);
  });

  test(
      'a late audio reply cannot cross a re-confirmation of the exact same endpoint',
      () async {
    await CloudTtsProvider.select('cloud');
    final old = CloudTtsProvider();
    final pending = expectLater(old.speak('delayed speech', null, 1, 1),
        throwsA(isA<CloudServiceException>()));
    try {
      await arrived.future.timeout(const Duration(seconds: 5));
      await CloudServiceProfile.confirm(
          await CloudServiceProfile.preview(), {'tts'});
      expect(old.current, isFalse);
      expect(CloudTtsProvider.currentId, 'cloud');
    } finally {
      release.complete();
    }
    await pending.timeout(const Duration(seconds: 5));
    await CloudTtsProvider().speak('fresh speech', null, 1, 1);
    expect(sent.map((s) => s['input']), ['delayed speech', 'fresh speech']);
  });

  test(
      'legacy matching choices migrate, a different library or destination receives no grant',
      () async {
    const key = 'localSyncAccount.cloudSpeechMode';
    await prefs.prefs.setString(key, '${CloudTtsProvider.scope}:cloud');
    expect(CloudTtsProvider.currentId, 'cloud');
    await edit({'model': 'tts-2'});
    await sync();
    expect(CloudTtsProvider.currentId, 'cloud');
    final old = CloudTtsProvider();
    final source = prefs.prefs.getString('localSyncAccount.cloudServices.v1')!;
    await open({...auth, 'libraryId': 'other-local-fixture'});
    await prefs.prefs.setString('localSyncAccount.cloudServices.v1', source);
    expect(CloudTtsProvider.currentId, 'system');
    expect(old.current, isFalse);
    await open(auth);
    expect(CloudTtsProvider.currentId, 'cloud');
    await edit({'baseUrl': '$voiceUrl/elsewhere'});
    await sync();
    expect(CloudTtsProvider.currentId, 'system');
    expect(CloudTtsProvider.needsReview, isTrue);
    expect(old.current, isFalse);
    await CloudTtsProvider.select('cloud');
    await edit({'engine': 'custom'});
    await sync();
    expect(CloudTtsProvider.needsReview, isTrue);
    await CloudTtsProvider.select('cloud');
    await edit({'baseUrl': '$voiceUrl/elsewhere?tenant=private'});
    await sync();
    expect(CloudTtsProvider.needsReview, isTrue);
    expect(CloudTtsProvider.destination, isNot(contains('tenant')));
    await CloudTtsProvider.select('system');
    expect(CloudTtsProvider.needsReview, isFalse);
    expect(sent, isEmpty);
  });

  test(
      'a change discovered before sync blocks the old client and custom instructions also invalidate',
      () async {
    await edit({'engine': 'custom'});
    await sync();
    await CloudTtsProvider.select('cloud');
    final old = CloudTtsProvider();
    await edit({'instructions': 'fixture direction C'});
    await expectLater(old.speak('must not leave the library', null, 1, 1),
        throwsA(isA<CloudServiceException>()));
    expect(sent, isEmpty);
    expect(old.current, isFalse);
    await sync();
    expect(CloudTtsProvider.currentId, 'cloud');
    await CloudTtsProvider().speak('new', null, 1, 1);
    expect(sent.single['instructions'], 'fixture direction C');
    await edit({'instructions': ''});
    expect(await sync(), {'tts'});
    await CloudTtsProvider().speak('clear', null, 1, 1);
    expect(sent.last.containsKey('instructions'), isFalse);
  });

  test(
      'instruction-only edit invalidates cached audio and keeps unrelated revisions out',
      () async {
    await CloudTtsProvider.select('cloud');
    final cache = ReadingCache(path: '${root.path}/cache.db');
    addTearDown(cache.close);
    Future<Uint8List> clip(String text) {
      final backend = CloudTtsProvider();
      return cache.audio('book', backend.voiceDigest(text, 1, 1),
          () => backend.speak(text, null, 1, 1));
    }

    final first = await clip('one');
    expect(await clip('one'), first);
    expect(sent.single['instructions'], 'fixture direction A');
    await put({
      'search': {'baseUrl': '$voiceUrl/search'}
    });
    expect(await sync(), isEmpty);
    expect(await clip('one'), first);
    final old = CloudTtsProvider();
    await edit({'instructions': 'fixture direction B'});
    await sync();
    final replay = await clip('one');
    await clip('two');
    expect(replay, isNot(first));
    expect(old.current, isFalse);
    expect(sent.map((s) => s['instructions']),
        ['fixture direction A', 'fixture direction B', 'fixture direction B']);
    await edit({'instructions': ' fixture direction B  '});
    expect(await sync(), isEmpty);
    expect(await clip('one'), replay);
    expect(sent, hasLength(3));
    for (final k in prefs.prefs.getKeys()) {
      final text = prefs.prefs.get(k).toString();
      expect(text, isNot(contains('fixture direction')));
      expect(text, isNot(contains('only-at-proxy')));
    }
  });

  test(
      'a legacy cache without instructions metadata is retired even when instructions are now empty',
      () async {
    await edit({'instructions': ''});
    await sync();
    const key = 'localSyncAccount.cloudServices.v1';
    final old = jsonDecode(prefs.prefs.getString(key)!);
    old['tts']['config'].remove('instructionsHash');
    await prefs.prefs.setString(key, jsonEncode(old));
    await prefs.prefs.setString(
        'localSyncAccount.cloudSpeechMode', '${CloudTtsProvider.scope}:cloud');
    final digest = CloudTtsProvider().voiceDigest('one', 1, 1);
    expect(await sync(), {'tts'});
    expect(CloudTtsProvider.currentId, 'cloud');
    expect(CloudTtsProvider().voiceDigest('one', 1, 1), isNot(digest));
    expect(await sync(), isEmpty);
    expect(sent, isEmpty);
  });
}
