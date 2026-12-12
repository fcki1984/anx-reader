import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestRef extends Fake implements WidgetRef {
  _TestRef(this.container);
  final ProviderContainer container;

  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('history reflects the new service and retains the original title',
      () async {
    final directory = Directory.systemTemp.createTempSync('anx_chat_route_');
    testDocumentsPathOverride = '${directory.path}/docs';
    testCacheDirOverride = directory;
    addTearDown(() {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      directory.deleteSync(recursive: true);
    });
    final ref = _TestRef(ProviderContainer());
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    final history = ref.read(aiHistoryProvider.notifier);
    const original = AiChatHistoryEntry(
      id: 'old',
      serviceId: 'alpha',
      model: 'text',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [],
      customTitle: 'My title',
    );
    await history.upsert(original);
    chat.selectSessionRoute(AiRoute(providerId: 'beta', model: 'text'));
    chat.loadHistoryEntry(original);
    expect(chat.sessionRoute, isNull);
    // The first event is the saved draft, before generation starts.
    await chat
        .sendMessageStream(
          'question',
          ref,
          false,
          scenario: AiScenario.chat,
          route: AiRoute(providerId: 'beta', model: 'other'),
        )
        .first;
    final entry = (await AiHistoryStore.readHistory()).single;
    expect(entry.serviceId, 'beta');
    expect(entry.model, 'other');
    expect(entry.createdAt, 1);
    expect(entry.customTitle, 'My title');
  });
}
