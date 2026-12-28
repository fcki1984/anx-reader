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
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/cloud_shelf.dart';
import '../support/cloud_task_requests.dart';
import '../support/cloud_test_server.dart';

void main() => verifyServiceHandoff('windows');

// Sync is a singleton notifier and can only be mounted in one container per
// isolate. The Android test imports this fixture into a second test isolate.
void verifyServiceHandoff(String platform) {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      '$platform follows browser task defaults through syncProvider and the native SDK',
      () async {
    final (container, meter, _, browser) =
        await openCloudShelf(platform: platform);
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
    final efforts = <String>[];
    const targets = {
      'bookAgent': 'book-check',
      'webAgent': 'web-check',
      'followUp': 'next-question',
      'memory': 'remember',
      'compression': 'summarize',
    };
    gateway.listen((req) async {
      expect(req.uri.path, anyOf('/v1/chat/completions', '/v1/responses'));
      expect(req.headers.value('authorization'), 'Bearer $key');
      expect(req.headers.value('x-anx-library'), isNull);
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      requests.add(data['model']);
      if (data['stream'] == true) {
        expect(req.uri.path, '/v1/responses');
        expect(data['model'], targets.values.elementAt(efforts.length));
        expect(data['reasoning_effort'], isNull);
        efforts.add(data['reasoning']['effort']);
        req.response.headers.contentType = ContentType('text', 'event-stream');
        final event = jsonEncode({
          'type': 'response.completed',
          'response': {
            'id': 'r',
            'status': 'completed',
            'object': 'response',
            'output': [
              {
                'type': 'message',
                'role': 'assistant',
                'content': [
                  {
                    'type': 'output_text',
                    'text': taskReplies[efforts.length - 1]
                  }
                ],
              }
            ]
          }
        });
        req.response.write('data: $event\n\n');
      } else {
        expect(req.uri.path, '/v1/chat/completions');
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"text":"ok"}');
      }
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
      'ANX_SYNTHETIC_DEVICE': platform,
      if (Platform.environment['ANX_BROWSER_FONTS'] case final fontFile?)
        'FONTCONFIG_FILE': fontFile,
    });
    stdout.write(web.stdout);
    expect(web.exitCode, 0, reason: '${web.stderr}');
    await waitForSync(() async =>
        container.read(aiProvidersProvider).isNotEmpty &&
        cloudOptionalRoute('memory') != null);
    await sync.waitUntilSyncQueueIdleForTesting();
    expect(meter.events, greaterThan(0));
    expect(meter.requests, contains('GET /api/services/config'));
    final catalog = container.read(aiProvidersProvider);
    expect(catalog.single.apiKeys, isEmpty);
    expect(resolveAiProvider(catalog, AiScenario.chat)!.model, 'reader');
    expect(resolveAiProvider(catalog, AiScenario.ocr)!.model, 'recognize');
    expect(getScenarioEffort(AiScenario.chat), AiReasoningEffort.medium);
    for (final task in targets.entries) {
      expect(cloudOptionalRoute(task.key)?.model, task.value);
    }
    expect(SearchAgent.book.provider?.model, 'book-check');
    expect(SearchAgent.web.provider?.model, 'web-check');
    expect(MemoryBackground.target?.model, 'remember');
    expect(CompactionOptions.read().model(null)?.model, 'summarize');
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
    // No implicit authorization when a default is saved. Tests below opt
    // in to separate requests on this synthetic device only.
    await exerciseCloudTasks(resolveAiProvider(catalog, AiScenario.chat)!);
    expect(requests, ['reader', 'recognize', ...targets.values]);
    expect(efforts, ['low', 'medium', 'high', 'medium', 'low']);
    stdout
        .writeln('PASS $platform /v1/responses ${requests.skip(2).join(", ")} '
            'with reasoning.effort ${efforts.join(", ")}.');
    final main = AiRoute(providerId: catalog.single.id, model: 'reader');
    await SearchAgent.book.selectFor('agent', main);
    expect(SearchAgent.book.providerFor('agent')?.model, 'reader');
    expect(SearchAgent.book.providerFor('other')?.model, 'book-check');
    await SearchAgent.book.selectFor('agent', null);
    expect(SearchAgent.book.providerFor('agent')?.model, 'book-check');
    await SearchAgent.web.selectFor('agent', null, off: true);
    expect(SearchAgent.web.providerFor('agent'), isNull);
    expect(SessionTools('agent').web, isFalse);
    final update =
        await http.put(Uri.parse('${browser.baseUrl}/api/services/config'),
            headers: {
              'Authorization': 'Bearer ${browser.token}',
              'X-Anx-Library': browser.libraryId,
              'X-Anx-Generation': browser.generation,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'ai': {'taskDefaults': {}}
            }));
    expect(update.statusCode, 200, reason: update.body);
    await cycle(SyncTrigger.manual);
    expect(SearchAgent.book.provider, isNull);
    expect(SearchAgent.web.provider, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.target, isNull);
    expect(CompactionOptions.read().enabled, isFalse);
    expect(
        CompactionOptions.read()
            .model(resolveAiProvider(loadAiProviders(), AiScenario.chat)),
        isNull);
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(requests, hasLength(7));
    await cycle(SyncTrigger.auto);
    meter.reset();
    await cycle(SyncTrigger.auto);
    expect(meter.requests, ['POST /api/sync/progress']);
    stdout.writeln(
        'PASS $platform browser save -> SSE and sync -> native Chat/OCR and all five Responses task requests -> session override, follow, stop. No unapproved calls.');
  },
      timeout: const Timeout(Duration(minutes: 4)),
      skip: Platform.environment['ANX_TEST_SERVICE_HANDOFF'] != '1'
          ? 'Requires a local browser, Playwright and the Web client test dependencies'
          : false);
}
