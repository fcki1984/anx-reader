import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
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
    final original = prefs.getString('aiProviders');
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
      if (original == null) {
        await prefs.remove('aiProviders');
      } else {
        await prefs.setString('aiProviders', original);
      }
      await dir.delete(recursive: true);
    });
    await prefs.setString('aiProviders', jsonEncode([provider]));
    await sync('source', true);
    await prefs.setString(
        'aiProviders',
        jsonEncode([
          for (final service in buildDefaultAiServices())
            service.template.copyWith(isBuiltin: true, enabled: false),
        ]));
    await sync('phone', false);
    expect(loadAiProviders(), isEmpty);
    expect(server.payload('phone'), isNot(contains('test-only')));
    await sync('phone', true);
    await prefs.reload();
    expect(loadAiProviders().single.currentApiKey, 'test-only');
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
    debugPrint('Android providers: PASS legacy migration and opt-in key sync');
  });
}
