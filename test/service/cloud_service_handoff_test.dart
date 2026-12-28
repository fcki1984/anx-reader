import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/cloud_ai_client.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';
import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('empty native cloud follows later Web choices through syncProvider',
      () async {
    final (container, meter, _, browser) =
        await openCloudShelf(platform: 'windows');
    final sync = container.read(syncProvider.notifier);
    Future<SyncV2Report> cycle(SyncTrigger trigger) async {
      await sync.waitUntilSyncQueueIdleForTesting();
      await sync.syncData(SyncDirection.both, null,
          bypassCooldown: true, trigger: trigger);
      await sync.waitUntilSyncQueueIdleForTesting();
      final report = (await container.read(syncV2ReportProvider.future))!;
      expect(report.success, isTrue, reason: sync.lastSyncError);
      return report;
    }

    await cycle(SyncTrigger.manual);
    expect(container.read(aiProvidersProvider), isEmpty);
    expect(CloudAi.active, isFalse);
    final gateway = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => gateway.close(force: true));
    const key = 'loopback-fixture-with-no-external-access';
    final requests = <String>[];
    gateway.listen((req) async {
      expect(req.uri.path, '/v1/chat/completions');
      expect(req.headers.value('authorization'), 'Bearer $key');
      expect(req.headers.value('x-anx-library'), isNull);
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      requests.add(data['model']);
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"text":"ok"}');
      await req.response.close();
    });

    // Keep an already-open provider list alive. The same browser save must
    // update it through SSE and a subsequent user-initiated refresh.
    meter.reset();
    final web = await Process.run('node', [
      'scripts/cloud_browser_service_handoff.mjs'
    ], environment: {
      'ANX_SYNTHETIC_PORT': '${Uri.parse(browser.baseUrl).port}',
      'ANX_SYNTHETIC_GATEWAY': '${gateway.port}',
      'ANX_SYNTHETIC_PW': cloudTestPassword,
      'ANX_SYNTHETIC_KEY': key,
    });
    stdout.write(web.stdout);
    expect(web.exitCode, 0, reason: '${web.stderr}');
    await waitForSync(
        () async => container.read(aiProvidersProvider).isNotEmpty);
    await sync.waitUntilSyncQueueIdleForTesting();
    expect(meter.events, greaterThan(0));
    expect(meter.requests, contains('GET /api/services/config'));
    final catalog = container.read(aiProvidersProvider);
    expect(catalog.single.apiKeys, isEmpty);
    expect(resolveAiProvider(catalog, AiScenario.chat)!.model, 'reader');
    expect(resolveAiProvider(catalog, AiScenario.ocr)!.model, 'recognize');
    expect(getScenarioEffort(AiScenario.chat), AiReasoningEffort.medium);
    for (final name in [
      'bookAgent',
      'webAgent',
      'followUp',
      'memory',
      'compression'
    ]) {
      expect(cloudOptionalRoute(name)?.model, 'quick');
    }
    expect(SearchAgent.book.route, isNull);
    expect(SearchAgent.web.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(CompactionOptions.read().enabled, isNot(true));
    expect(automaticAiTitles, isFalse);
    expect(getAiRoute(AiScenario.followUp), isNull);
    final session = CloudAi.scope;
    await cycle(SyncTrigger.manual);
    expect(CloudAi.scope, session);
    expect(await sync.pendingPreferences(), isEmpty);
    expect(requests, isEmpty);
    for (final field in Prefs().prefs.getKeys()) {
      expect(Prefs().prefs.get(field).toString(), isNot(contains(key)),
          reason: field);
    }
    for (final scene in [AiScenario.chat, AiScenario.ocr]) {
      final model = resolveAiProvider(catalog, scene)!;
      final client = CloudAiClient(model);
      try {
        final response = await client.post(Uri.parse('https://unused.invalid/'),
            body: jsonEncode({'model': model.model, 'messages': []}));
        expect(response.statusCode, 200);
        expect(jsonDecode(response.body)['text'], 'ok');
      } finally {
        client.close();
      }
    }
    expect(requests, ['reader', 'recognize']);
    await cycle(SyncTrigger.auto);
    meter.reset();
    await cycle(SyncTrigger.auto);
    expect(meter.requests, ['POST /api/sync/progress']);
    stdout.writeln(
        'PASS first sign-in -> browser edit -> native SSE -> manual refresh -> native Chat/OCR; active model list refreshed, no missing settings, no automatic model requests, compact progress retained.');
  },
      timeout: const Timeout(Duration(minutes: 4)),
      skip: Platform.environment['ANX_TEST_SERVICE_HANDOFF'] != '1'
          ? 'Requires a local browser, Playwright and the Web client test dependencies'
          : false);
}
