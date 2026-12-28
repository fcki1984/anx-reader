import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late HttpServer server;
  late Map<String, dynamic> config;
  late Map<String, dynamic> auth;
  late List<({String path, String method, HttpHeaders headers, String body})>
      calls;
  late int status;
  late String translationScope;
  Completer<void>? gate, arrived;
  const path = '/api/services/model/echo';
  final headers = {
    'x-anx-model': base64Url.encode(utf8.encode('m')),
    'x-anx-stream': '1',
    'x-anx-protocol': 'openai',
    'x-anx-affinity': 'a' * 64,
    'authorization': 'Bearer private',
    'x-api-key': 'private',
    'cookie': 'private',
    'x-anx-services-version': '999',
  };
  final blocked = throwsA(isA<CloudServiceException>());
  final stale = throwsA(isA<CloudServiceException>()
      .having((e) => e.code, 'code', 'services_changed'));

  Future<void> connect(Map<String, dynamic> login) async {
    await LibraryWorkspace.scheduleCloud(login);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
  }

  Future<void> choose(Set<String> names) async =>
      CloudServiceProfile.confirm(await CloudServiceProfile.preview(), names);

  setUp(() async {
    status = 200;
    translationScope = 'scope-A';
    calls = [];
    gate = arrived = null;
    config = {
      'revision': 15,
      'ai': {
        'providers': [
          {
            'id': 'echo',
            'name': 'Demo',
            'baseUrl': 'https://example.invalid/v1',
            'model': 'm',
            'models': ['m', 'other'],
            'apiKey': 'private',
            'apiKeyPreview': 'private',
            'headers': {'Authorization': 'private'},
            'hasApiKey': true,
            'modelProtocols': {'other': 'gemini', 'extra': 'private'},
            'modelContextLimits': {'m': 32000, 'extra': 456},
          }
        ],
        'scenes': {
          'chat': {'id': 'echo', 'model': 'm', 'secret': 'private'},
          'title': null
        },
        'activeProviderId': 'echo',
        'routes': {
          'chat': {'id': 'echo', 'model': 'm', 'secret': 'private'}
        },
        'efforts': {'chat': 'low'},
      },
      'search': {'baseUrl': 'https://search.invalid', 'hasApiKey': true},
      'mineru': {'baseUrl': 'https://mineru.net', 'hasApiKey': false},
      'translate': {
        'provider': 'custom',
        'effectiveBaseUrl': 'https://translate.invalid/api?region=private',
        'apiKey': 'private',
        'headers': {'secret': 'private'}
      },
      'tts': {
        'engine': 'openai',
        'baseUrl': 'https://voice.invalid',
        'voice': 'one'
      },
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      final route = req.uri.toString();
      calls.add(
          (path: route, method: req.method, headers: req.headers, body: body));
      try {
        res.headers.contentType = ContentType.json;
        if (route == '/api/services/config') {
          if (arrived != null && !arrived!.isCompleted) {
            arrived!.complete();
            await gate!.future;
          }
          res.write(jsonEncode(config));
        } else if (req.uri.path == '/api/translate/profile') {
          res.write(
              jsonEncode({'provider': 'custom', 'scope': translationScope}));
        } else {
          res.statusCode = status;
          if (status == 302) res.headers.set('location', '/untrusted');
          if (route == path && gate != null) {
            res.headers.contentType = ContentType('text', 'event-stream');
            res.bufferOutput = false;
            res.write('data: first\n\n');
            await res.flush();
            await gate!.future;
            res.write('data: second\n\n');
          } else if (route == '/api/tts/synthesize') {
            res.add([1, 2, 3]);
          } else {
            res.write(status == 200
                ? '{"ok":true}'
                : '{"code":"services_changed","secret":"private"}');
          }
        }
        await res.close();
      } on IOException {
        // Cancellation deliberately closes the socket.
      }
    });
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    auth = {
      'url': 'http://127.0.0.1:${server.port}',
      'libraryId': 'lib',
      'generation': 'a',
      'deviceId': 'phone',
      'token': 'fixture'
    };
    await connect(auth);
  });
  tearDown(() async {
    if (gate != null && !gate!.isCompleted) gate!.complete();
    await server.close(force: true);
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
  });

  test(
      'existing opt-ins follow edits, chat overrides stay pinned, stops never revive hints',
      () async {
    const main = AiRoute(providerId: 'echo', model: 'm');
    const other = AiRoute(providerId: 'echo', model: 'other');
    const tasks = [
      'bookAgent',
      'webAgent',
      'followUp',
      'memory',
      'compression'
    ];
    final ai = config['ai'];
    final provider = ai['providers'][0];
    provider['modelProtocols']['other'] = 'responses';
    Map<String, dynamic> selections(String model) => {
          for (final name in tasks)
            name: {'id': 'echo', 'model': model, 'effort': 'high'},
        };
    ai['optionalModels'] = selections('other');
    await choose({'ai'});
    for (final name in tasks) {
      expect(cloudOptionalRoute(name), isNull);
    }
    expect(SearchAgent.book.provider, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(CompactionOptions.read().enabled, isNot(true));
    expect(getAiRoute(AiScenario.followUp), isNull);
    await SearchAgent.book.select(main);
    await SearchAgent.web.select(main);
    await MemoryBackground.configure(main, enabled: true);
    await setAiRoute(AiScenario.followUp, main);
    await const CompactionOptions(enabled: true, route: main).save();
    await SearchAgent.book.selectFor('one', main);
    await SearchAgent.web.selectFor('one', null, off: true);

    Future<void> refresh(Map<String, dynamic> defaults) async {
      ai['taskDefaults'] = defaults;
      config['revision']++;
      await CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true);
    }

    await refresh(selections('other'));
    expect(SearchAgent.book.route, other);
    expect(SearchAgent.web.route, other);
    expect(SearchAgent.book.provider?.reasoningEffort, AiReasoningEffort.high);
    expect(SearchAgent.book.routeFor('one'), main);
    expect(SearchAgent.web.routeFor('one'), isNull);
    expect(SearchAgent.web.routeFor('two'), other);
    expect(MemoryBackground.enabled, isTrue);
    expect(MemoryBackground.route, other);
    expect(MemoryBackground.target?.reasoningEffort, AiReasoningEffort.high);
    expect(CompactionOptions.read().enabled, isTrue);
    expect(CompactionOptions.read().model(null)?.model, 'other');
    expect(getAiRoute(AiScenario.followUp), other);
    expect(getScenarioEffort(AiScenario.followUp), AiReasoningEffort.high);
    await refresh(selections('m'));
    expect(SearchAgent.book.routeFor('two'), main);
    expect(MemoryBackground.route, main);
    expect(CompactionOptions.read().model(null)?.model, 'm');
    expect(getAiRoute(AiScenario.followUp), main);
    await SearchAgent.web.select(null);
    await refresh(selections('other'));
    expect(SearchAgent.web.providerFor('two'), isNull);
    await SearchAgent.web.select(cloudOptionalRoute('webAgent'));
    expect(SearchAgent.book.routeFor('one'), main);
    await SessionTools('one').followGlobal();
    expect(SearchAgent.book.routeFor('one'), other);
    expect(SearchAgent.web.routeFor('one'), other);
    expect(SessionTools('one').web, isFalse);
    await SearchAgent.book.selectFor('one', main);
    provider['modelProtocols']['m'] = 'gemini';
    await refresh(selections('other'));
    expect(SearchAgent.book.providerFor('one'), isNull);
    expect(SearchAgent.book.providerFor('two')?.model, 'other');
    await refresh({for (final name in tasks) name: null});
    expect(SearchAgent.book.route, isNull);
    expect(SearchAgent.web.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.target, isNull);
    expect(CompactionOptions.read().enabled, isFalse);
    expect(getAiRoute(AiScenario.followUp), isNull);
    await refresh(selections('other'));
    expect(MemoryBackground.enabled, isFalse);
    expect(CompactionOptions.read().enabled, isFalse);
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(calls.every((c) => c.path == '/api/services/config'), isTrue);
  });

  test('only affected extra requests lose permission after a catalog change',
      () async {
    Future<Set<String>> refresh() =>
        CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true);
    final ai = config['ai'];
    ai['scenes']['title'] = {'id': 'echo', 'model': 'm'};
    final provider = ai['providers'][0];
    await choose({'ai'});
    const main = AiRoute(providerId: 'echo', model: 'm');
    const other = AiRoute(providerId: 'echo', model: 'other');
    await SearchAgent.book.select(main);
    await SearchAgent.web.select(other);
    await MemoryBackground.configure(other, enabled: true);
    await MemoryBackground.setRules('keep my instructions');
    await setAiRoute(AiScenario.followUp, main);
    automaticAiTitles = true;
    await const CompactionOptions(
            route: main, enabled: true, batch: 7, template: 'local template')
        .save();
    final oldKey = CloudAi.scopedKey('autoChatTitles');
    final oldReceipts = CloudAi.receiptKey('localReadingMemory.personal.background.');
    await Prefs().prefs.setString('${oldReceipts}usage', '{"calls":12}');
    for (var i = 0; i < 128; i++) {
      await Prefs().prefs.setString('${oldReceipts}last.$i', 'completion-$i');
    }
    final first = CloudServiceProfile.client('ai');
    provider['name'] = 'Renamed';
    ai['efforts']['chat'] = 'high';
    ai['optionalModels'] = {
      'memory': {'id': 'echo', 'model': 'm'}
    };
    config['revision']++;
    expect(await refresh(), {'ai'});
    expect(CloudAi.scope, isNot(first.scope));
    await expectLater(first.forward(path, Stream.value([1]), headers), blocked);
    expect(CloudAi.scopedKey('autoChatTitles'), oldKey);
    expect(automaticAiTitles, isTrue);
    expect(SearchAgent.book.route, main);
    expect(SearchAgent.web.route, other);
    expect(MemoryBackground.route, other);
    expect(MemoryBackground.enabled, isTrue);
    expect(CompactionOptions.read().enabled, isTrue);
    expect(getAiRoute(AiScenario.followUp), main);
    provider['modelProtocols']['other'] = 'responses';
    config['revision']++;
    expect(await refresh(), {'ai'});
    expect(SearchAgent.web.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.customRules, 'keep my instructions');
    expect(automaticAiTitles, isTrue);
    expect(SearchAgent.book.route, main);
    expect(CompactionOptions.read().enabled, isTrue);
    expect(getAiRoute(AiScenario.followUp), main);
    provider['baseUrl'] = 'https://other.invalid/v1';
    config['revision']++;
    expect(await refresh(), {'ai'});
    expect(SearchAgent.book.route, isNull);
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(automaticAiTitles, isFalse);
    expect(CompactionOptions.read().enabled, isFalse);
    expect(CompactionOptions.read().template, 'local template');
    expect(CompactionOptions.read().batch, 7);
    expect(MemoryBackground.customRules, 'keep my instructions');
    expect(MemoryBackground.calls, 12);
    expect(CloudAi.receiptKey('localReadingMemory.personal.background.'), oldReceipts);
    expect(
        Prefs().prefs.getKeys().where((key) => key.contains('background.last.')),
        hasLength(128));
    await connect(auth);
    expect(automaticAiTitles, isFalse);
    expect(MemoryBackground.enabled, isFalse);
    expect(SearchAgent.web.route, isNull);
    expect(MemoryBackground.customRules, 'keep my instructions');
    expect(MemoryBackground.calls, 12);
    await connect({...auth, 'generation': 'different'});
    await choose({'ai'});
    expect(MemoryBackground.customRules, isNull);
    expect(MemoryBackground.calls, 0);
    expect(CompactionOptions.read().template, isEmpty);
    expect(calls.every((c) => c.path == '/api/services/config'), isTrue);
  });

  test('an open preview cannot reinstate a service replaced in the meantime',
      () async {
    final old = await CloudServiceProfile.preview();
    expect(old.isCurrent, isTrue);
    config['revision']++;
    config['ai']['providers'][0]['baseUrl'] = 'https://updated.invalid/v1';
    await CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true);
    expect(old.isCurrent, isFalse);
    await expectLater(CloudServiceProfile.confirm(old, {'ai'}), stale);
    expect(CloudAi.selected!['providers'][0]['baseUrl'], 'https://updated.invalid/v1');
    config['revision']--;
    await expectLater(CloudServiceProfile.preview(), stale);
    expect(CloudServiceProfile.available('ai'), isTrue);
    expect(calls.where((c) => c.method == 'POST'), isEmpty);
  });

  test('withdrawing the service pauses tasks even if restored unchanged',
      () async {
    Future<Set<String>> refresh() =>
        CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true);
    await refresh();
    await const CompactionOptions(enabled: true, template: 'local').save();
    const main = AiRoute(providerId: 'echo', model: 'm');
    await SearchAgent.book.select(main);
    await MemoryBackground.configure(main, enabled: true);
    await MemoryBackground.setRules('keep this');
    final removed = config.remove('ai');
    await refresh();
    config['ai'] = removed;
    await refresh();
    expect(SearchAgent.book.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.customRules, 'keep this');
    expect(CompactionOptions.read().enabled, isFalse);
    expect(CompactionOptions.read().template, 'local');
  });

  test('a change made during discovery wins over the delayed response',
      () async {
    gate = Completer<void>();
    arrived = Completer<void>();
    final sync = CloudServiceProfile.reconcile(
        enabled: {'ai', 'search'}, current: () => true);
    await arrived!.future;
    await CloudServiceProfile.disable('ai');
    gate!.complete();
    expect(await sync, {'search'});
    expect(CloudServiceProfile.deviceOnly('ai'), isTrue);
    expect(CloudServiceProfile.selected('ai'), isNull);
    expect(CloudServiceProfile.available('search'), isTrue);
    expect(CloudServiceProfile.available('tts'), isFalse);
    calls.clear();
    expect(
        await CloudServiceProfile.reconcile(
            enabled: {'ai'}, current: () => true),
        isEmpty);
    expect(calls, isEmpty);
    await CloudServiceProfile.resume('ai');
    expect(
        await CloudServiceProfile.reconcile(
            enabled: {'ai'}, current: () => true),
        {'ai'});
    expect(CloudServiceProfile.available('ai'), isTrue);
  });

  test('disabled grants while fetching discard the response in full', () async {
    var allowed = true;
    gate = Completer<void>();
    arrived = Completer<void>();
    final sync = CloudServiceProfile.reconcile(
        enabled: {'ai', 'tts'}, current: () => allowed);
    await arrived!.future;
    allowed = false;
    gate!.complete();
    await expectLater(sync, blocked);
    expect(CloudServiceProfile.selected('ai'), isNull);
    expect(CloudServiceProfile.selected('tts'), isNull);
  });

  test(
      'removal deactivates the bound provider without redirecting existing work',
      () async {
    Future<Set<String>> refresh() =>
        CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true);
    expect(await refresh(), {'ai'});
    final first = CloudServiceProfile.client('ai');
    final ai = config.remove('ai');
    expect(await refresh(), {'ai'});
    expect(CloudServiceProfile.selected('ai'), isNotNull);
    expect(CloudServiceProfile.available('ai'), isFalse);
    expect(() => CloudServiceProfile.client('ai'), stale);
    expect(await refresh(), isEmpty);
    config['ai'] = ai;
    expect(await refresh(), {'ai'});
    expect(CloudServiceProfile.available('ai'), isTrue);
    expect(CloudServiceProfile.scope('ai'), isNot(first.scope));
    await expectLater(first.forward(path, Stream.value([1]), headers), blocked);
    expect(calls.every((c) => c.path == '/api/services/config'), isTrue);
  });

  test(
      'translation binds book and language choices to one server scope across batches',
      () async {
    await choose({'translate'});
    final client = CloudServiceProfile.client('translate');
    final body = {
      'bookKey': 'a/b&c',
      'sourceLang': 'auto',
      'targetLang': 'de',
      'texts': ['private text'],
      'extra': 'not a query'
    };
    expect(await client.post('/api/translate', body), {'ok': true});
    final profile = calls[calls.length - 2];
    expect(Uri.parse(profile.path).queryParameters, {
      'bookKey': 'a/b&c',
      'sourceLang': 'auto',
      'targetLang': 'de',
    });
    expect(profile.method, 'GET');
    expect(profile.headers.value('x-anx-services-version'), '15');
    expect(calls.last.path, '/api/translate');
    expect(calls.last.headers.value('x-anx-services-version'), '15');
    expect(jsonDecode(calls.last.body)['scope'], 'scope-A');
    translationScope = 'scope-B';
    await expectLater(client.post('/api/translate', body), stale);
    await expectLater(client.bytes('/api/translate', body), blocked);
    await expectLater(
        client.forward('/api/translate', Stream.value([1]), {}), blocked);
    expect(calls.where((r) => r.method == 'POST'), hasLength(1));
  });

  test(
      'a provider with all keys stopped is unavailable and cannot receive content',
      () async {
    await choose({'ai'});
    final client = CloudServiceProfile.client('ai');
    config['ai']['providers'][0]['available'] = false;
    final preview = await CloudServiceProfile.preview();
    expect(preview.group('ai'), isNull);
    await expectLater(CloudServiceProfile.confirm(preview, {'ai'}), blocked);
    await expectLater(client.forward(path, Stream.value([1]), headers), stale);
    expect(calls.where((r) => r.method == 'POST'), isEmpty);
  });

  test(
      'preview is opt-in and immutable, selected service fields stay out of sync and ZIP',
      () async {
    expect(calls, isEmpty);
    expect(() => CloudServiceProfile.client('ai'), blocked);
    await Prefs().prefs.setString('selectedAiService', 'local');
    final before = Prefs().prefs.getKeys();
    final preview = await CloudServiceProfile.preview();
    expect(preview.group('mineru'), isNull);
    expect(CloudServiceProfile.selected('ai'), isNull);
    preview.group('ai')!['providers'][0]['baseUrl'] = 'https://evil.invalid';
    await CloudServiceProfile.confirm(preview, {'ai', 'translate'});
    final saved = Prefs().prefs.getKeys().difference(before).single;
    final value = Prefs().prefs.getString(saved)!;
    for (final forbidden in [
      'private',
      'apiKeyPreview',
      '?region=',
      'headers',
      'fixture',
      'evil.invalid',
      'ignored.invalid',
      'voice.invalid',
      'search.invalid'
    ]) {
      expect(value, isNot(contains(forbidden)));
    }
    expect(CloudServiceProfile.selected('ai')!['scenes'], {
      'chat': {'id': 'echo', 'model': 'm'},
      'title': null
    });
    expect(CloudServiceProfile.selected('translate')!['baseUrl'],
        'https://translate.invalid/api');
    expect(Prefs().prefs.getString('selectedAiService'), 'local');
    expect(await Prefs().buildPrefsBackupMap(), isNot(contains(saved)));
    expect(await Prefs().buildLibraryBackupPrefsMap(), isNot(contains(saved)));
    expect(calls.single.path, '/api/services/config');
    await CloudServiceProfile.disable('ai');
    expect(CloudServiceProfile.selected('ai'), isNull);
    expect(CloudServiceProfile.available('translate'), isTrue);
  });

  test('only authorized model, path and headers reach the library', () async {
    await choose({'ai', 'tts'});
    final ai = CloudServiceProfile.client('ai');
    Future<dynamic> send(String route, Map<String, String> h) =>
        ai.forward(route, Stream.value(utf8.encode('{"model":"m"}')), h);
    for (final route in [
      '/api/services/search',
      '/api/services/config',
      '/api/services/model/other',
      '$path?key=x',
      'https://evil.invalid$path'
    ]) {
      await expectLater(send(route, headers), blocked);
    }
    for (final h in [
      {'x-anx-model': 'wrong'},
      {'x-anx-protocol': 'gemini'},
      {'x-anx-stream': 'yes'},
      {'x-anx-affinity': 'private'}
    ]) {
      await expectLater(send(path, {...headers, ...h}), blocked);
    }
    expect(calls, hasLength(1));
    final response = await ai.forward(
        path, Stream.value(utf8.encode('{"model":"m"}')), headers);
    expect(await response.stream.bytesToString(), '{"ok":true}');
    final req = calls.last;
    expect(req.body, '{"model":"m"}');
    expect(req.headers.value('authorization'), 'Bearer fixture');
    expect(req.headers.value('x-anx-services-version'), '15');
    expect(req.headers.value('x-anx-library'), 'lib');
    expect(req.headers.value('x-anx-generation'), 'a');
    expect(req.headers.value('x-anx-affinity'), 'a' * 64);
    expect(req.headers.value('cookie'), isNull);
    expect(req.headers.value('x-api-key'), isNull);
    expect(
        await CloudServiceProfile.client('tts')
            .bytes('/api/tts/synthesize', {}),
        [1, 2, 3]);
    status = 302;
    await expectLater(send(path, headers), blocked);
    expect(calls.last.path, path);
  });

  test(
      'unrelated config edits reuse consent, target and query-only edits block before any sensitive POST',
      () async {
    await choose({'search', 'translate'});
    final search = CloudServiceProfile.client('search');
    config['revision'] = 16;
    config['tts']['voice'] = 'two';
    expect(await search.post('/api/services/search', {}), {'ok': true});
    expect(calls.last.headers.value('x-anx-services-version'), '16');
    expect(
        (await CloudServiceProfile.preview())
            .matches('search', CloudServiceProfile.selected('search')!),
        isTrue);
    expect(CloudServiceProfile.scope('search'), search.scope);
    config['search']['baseUrl'] = 'https://new.invalid';
    config['revision'] = 17;
    await expectLater(
        search.post('/api/services/search', {'query': 'sensitive'}), stale);
    expect(CloudServiceProfile.selected('search')!['baseUrl'],
        'https://search.invalid');
    expect(CloudServiceProfile.available('search'), isFalse);
    expect(CloudServiceProfile.available('translate'), isTrue);
    config['translate']['effectiveBaseUrl'] =
        'https://translate.invalid/api?region=other';
    await expectLater(
        CloudServiceProfile.client('translate').post('/api/translate', {
          'texts': ['sensitive']
        }),
        stale);
    expect(calls.where((r) => r.body.contains('sensitive')), isEmpty);
    await choose({'search'});
    expect(CloudServiceProfile.available('search'), isTrue);
    await expectLater(search.post('/api/services/search', {}), blocked);
    status = 409;
    await expectLater(
        CloudServiceProfile.client('search').post('/api/services/search', {}),
        stale);
    expect(calls.where((r) => r.method == 'POST'), hasLength(2));
  });

  test(
      'paused, logged out, revoked and different generations cannot replay a selection or preview',
      () async {
    final preview = await CloudServiceProfile.preview();
    await CloudServiceProfile.confirm(preview, {'search'});
    final old = CloudServiceProfile.client('search');
    Prefs().saveCloudSyncEnabled(false);
    expect(CloudServiceProfile.scope('search'), old.scope);
    expect(() => CloudServiceProfile.client('search'), blocked);
    Prefs().saveCloudSyncEnabled(true);
    await expectLater(old.post('/api/services/search', {}), blocked);
    await expectLater(CloudServiceProfile.confirm(preview, {'ai'}), blocked);
    CloudServiceProfile.accessLost();
    expect(CloudServiceProfile.available('search'), isFalse);
    await Prefs().clearCloudSyncSession();
    expect(CloudServiceProfile.scope('search'), old.scope);
    expect(() => CloudServiceProfile.client('search'), blocked);
    await connect({...auth, 'generation': 'b'});
    expect(CloudServiceProfile.selected('search'), isNull);
    await connect({...auth, 'token': 'reauthenticated'});
    expect(CloudServiceProfile.scope('search'), old.scope);
    await LibraryWorkspace.scheduleLocal();
    expect(() => CloudServiceProfile.client('search'), blocked);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    expect(CloudServiceProfile.selected('search'), isNull);
    expect(calls, hasLength(1));
  });

  test(
      'disabling a service while the configuration GET is pending prevents POST',
      () async {
    await choose({'search'});
    gate = Completer();
    arrived = Completer();
    final result = expectLater(
        CloudServiceProfile.client('search')
            .post('/api/services/search', {'query': 'secret'}),
        blocked);
    await arrived!.future;
    await CloudServiceProfile.disable('search');
    gate!.complete();
    await result;
    expect(calls.map((r) => r.method), ['GET', 'GET']);
  });

  for (final action in ['pause', 'cancel', 'revoke', 'unsubscribe']) {
    test('open SSE terminates on $action even without a new chunk', () async {
      await choose({'ai'});
      gate = Completer();
      final token = CancelToken();
      final response = await CloudServiceProfile.client('ai').forward(
          path, Stream.value(utf8.encode('{}')), headers,
          cancelToken: token);
      expect(response.headers['content-type'], contains('event-stream'));
      final first = Completer<void>();
      final finished = Completer<void>();
      final sub = response.stream.listen((data) {
        expect(utf8.decode(data), contains('first'));
        first.complete();
      }, onError: (Object error) {
        expect(error, isA<CloudServiceException>());
        finished.complete();
      });
      await first.future;
      switch (action) {
        case 'pause':
          Prefs().saveCloudSyncEnabled(false);
        case 'cancel':
          token.cancel();
        case 'revoke':
          await CloudServiceProfile.disable('ai');
        case 'unsubscribe':
          await sub.cancel().timeout(const Duration(seconds: 3));
          return;
      }
      await finished.future.timeout(const Duration(seconds: 3));
      await sub.cancel();
    });
  }
}
