import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/settings_webdav.dart';

void registerProviderSettingsTest() {
  testWidgets('Android provider migration and opt-in key transfer',
      (tester) async {
    final prefs = Prefs().prefs;
    final original = {
      for (final key in [
        'aiProviders',
        'selectedAiService',
        'aiRoute_chat',
        'aiRoute_inline',
        'aiDefaultModel_test-connection',
        'enabledAiTools',
        'aiEnabledTools',
        'ttsVolume',
        'autoTranslateSelection'
      ])
        key: prefs.get(key),
    };
    final dir = await Directory.systemTemp.createTemp('provider-test');
    final server = SettingsWebDav();
    const provider = AiProvider(
        id: 'test-connection',
        title: 'Test connection',
        url: 'https://reader.invalid',
        protocol: AiProtocol.openai,
        model: 'example',
        apiKeys: [AiApiKey(id: 'k', key: 'test-only')]);
    Future<void> sync(String id, bool enabled) async {
      final store = SyncMetaStore(dbPathOverride: '${dir.path}/$id.db');
      try {
        await SyncOptionalModules.syncSettings(
            client: server,
            metaStore: store,
            clock: HlcClock(nodeId: id),
            localDeviceId: id,
            remoteDeviceIds: const ['source', 'phone'],
            syncGeneral: true,
            syncApiKeys: enabled,
            syncAppearance: false);
      } finally {
        await store.close();
      }
    }

    addTearDown(() async {
      for (final entry in original.entries) {
        final key = entry.key;
        switch (entry.value) {
          case String s:
            await prefs.setString(key, s);
          case bool b:
            await prefs.setBool(key, b);
          case double d:
            await prefs.setDouble(key, d);
          case List<String> tools:
            await prefs.setStringList(key, tools);
          case null:
            await prefs.remove(key);
        }
      }
      await dir.delete(recursive: true);
    });
    await prefs.setString('aiProviders', jsonEncode([provider]));
    await prefs.setString('selectedAiService', provider.id);
    await prefs.remove('aiDefaultModel_test-connection');
    await setAiRoute(AiScenario.inline, null);
    await prefs.setString('aiRoute_chat',
        jsonEncode(AiRoute(providerId: provider.id, model: provider.model)));
    await prefs.setStringList('enabledAiTools', ['notes_search']);
    await prefs.setStringList('aiEnabledTools', ['book_content_search']);
    await prefs.setDouble('ttsVolume', 0.9);
    await prefs.setBool('autoTranslateSelection', true);
    await sync('source', true);
    final entries = jsonDecode(server.payload('source'))['entries'] as Map;
    for (final key in [
      'enabledAiTools',
      'aiEnabledTools',
      'ttsVolume',
      'autoTranslateSelection'
    ]) {
      expect(entries.containsKey(key), isFalse, reason: key);
    }
    await prefs.setString('selectedAiService', 'another');
    await prefs.remove('aiRoute_chat');
    await prefs.setStringList('enabledAiTools', []);
    await prefs.setStringList('aiEnabledTools', []);
    await prefs.setDouble('ttsVolume', 0.2);
    await prefs.setBool('autoTranslateSelection', false);
    await prefs.setString(
        'aiProviders',
        jsonEncode([
          for (final service in buildDefaultAiServices())
            service.template.copyWith(isBuiltin: true, enabled: false),
        ]));
    await sync('phone', false);
    expect(loadAiProviders(), isEmpty);
    expect(Prefs().selectedAiService, provider.id);
    expect(getAiRoute(AiScenario.chat)?.model, provider.model);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    expect(server.payload('phone'), isNot(contains('test-only')));
    await sync('phone', true);
    await prefs.reload();
    expect(loadAiProviders().single.currentApiKey, 'test-only');
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat)?.model,
        provider.model);
    expect(prefs.getStringList('enabledAiTools'), isEmpty);
    expect(prefs.getStringList('aiEnabledTools'), isEmpty);
    expect(Prefs().ttsVolume, closeTo(0.2, 0.0001));
    expect(prefs.getBool('autoTranslateSelection'), isFalse);
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
            locale: Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: AiProviderListPage())));
    await tester.pumpAndSettle();
    expect(find.text('Test connection'), findsOneWidget);
    expect(find.text('OpenRouter'), findsNothing);
    await tester.tap(find.byTooltip('Add Provider'));
    await tester.pumpAndSettle();
    expect(find.text('OpenRouter'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());

    // A third device joined without key sync. Its own endpoint and key
    // must be used even after it adds the missing default model.
    final laptop = provider.copyWith(
        model: 'desktop',
        url: 'https://desktop.invalid',
        apiKeys: [const AiApiKey(id: 'local', key: 'local-only')]);
    await prefs.remove('aiDefaultModel_test-connection');
    await prefs.setString('aiProviders', jsonEncode([laptop]));
    await sync('laptop', false);
    await prefs.reload();
    expect(resolveAiProvider(loadAiProviders(), AiScenario.inline), isNull);
    await prefs.setString(
        'aiProviders',
        jsonEncode([
          laptop.copyWith(models: [provider.model])
        ]));
    await sync('laptop', false);
    await prefs.reload();
    final resolved = resolveAiProvider(loadAiProviders(), AiScenario.inline);
    expect(resolved?.model, provider.model);
    expect(resolved?.url, laptop.url);
    expect(resolved?.currentApiKey, 'local-only');
    for (final sensitive in ['test-only', 'local-only', 'desktop.invalid']) {
      expect(server.payload('laptop'), isNot(contains(sensitive)));
    }
    debugPrint('Android providers: PASS shared default with local credentials');
    debugPrint('Android providers: PASS legacy migration and opt-in key sync');
  });
}
