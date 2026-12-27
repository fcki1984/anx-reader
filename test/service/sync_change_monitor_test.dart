import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const account = {
    'url': 'https://example.test/books',
    'deviceId': 'phone',
    'generation': 'test',
    'libraryId': 'lib-a',
    'token': 'tok-a',
  };
  const other = {
    'url': 'https://example.test/books',
    'deviceId': 'phone',
    'generation': 'test',
    'libraryId': 'lib-b',
    'token': 'tok-b',
  };
  const delay = Duration(seconds: 6);
  final monitor = SyncChangeMonitor.instance;
  late Prefs prefs;
  late int calls;

  void acknowledge([SyncChangeSnapshot? snapshot]) {
    monitor.published(snapshot ?? monitor.capture(), {
      for (final m in SyncV2Module.values) m: SyncV2Status.completed,
    });
  }

  Future<void> switchTo(Map<String, dynamic> account) async {
    await LibraryWorkspace.scheduleCloud(account);
    LibraryWorkspace.simulateRestart();
    await prefs.initPrefs();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = Prefs();
    await switchTo(account);
    prefs.saveCloudSyncEnabled(true);
    prefs.syncGeneralSettings = true;
    calls = 0;
  });

  tearDown(() {
    monitor.resetForTesting();
    SyncDirtyTracker.instance.resetForTesting();
  });

  void watch() {
    acknowledge();
    monitor.start(() => calls++);
    addTearDown(monitor.stop);
  }

  testWidgets(
      'book and chat activity stays with the account across token changes and offline sign-in',
      (tester) async {
    watch();
    final tracker = SyncDirtyTracker.instance;
    tracker.markCoreDirty(bookId: 7);
    final started = tracker.localRevision;
    tracker.markAiHistoryDirty(titles: {'a': 'First'});
    tracker.markSyncedUpTo(started, clearAiHistory: true);
    expect(tracker.isCoreDirty, isFalse);
    expect(tracker.changedChats.single.title, 'First');
    prefs.saveCloudSyncEnabled(false);
    tracker.markCoreDirty(bookId: 9);
    await switchTo(other);
    expect(tracker.hasUnsyncedChanges, isFalse);
    expect(tracker.changedBooks, isEmpty);
    expect(tracker.changedChats, isEmpty);
    prefs.saveCloudSyncEnabled(true);
    tracker.markCoreDirty(bookId: 11);
    tracker.markSyncedUpTo(tracker.localRevision, clearAiHistory: true);
    await switchTo({...account, 'token': 'rotated'});
    expect(tracker.changedBooks.keys, [9]);
    expect(tracker.changedChats.single.title, 'First');
    monitor.stop();
  });

  testWidgets(
      'applying followed settings is not a new edit and does not hide a concurrent change',
      (tester) async {
    watch();
    const keys = {'ttsRate'};
    final start = monitor.capture();
    final before = monitor.capture(except: keys);
    prefs.ttsRate = 1.1;
    acknowledge(monitor.afterPull(start, before, keys));
    await tester.pump(delay);
    expect(monitor.pendingChanges.value, isEmpty);
    expect(calls, 0);
    final next = monitor.capture(except: keys);
    prefs.ttsRate = 1.2;
    monitor.acceptPulledSettings(next, keys);
    await tester.pump(delay);
    expect(monitor.pendingChanges.value, isEmpty);
    expect(calls, 0);
    final later = monitor.capture(except: keys);
    prefs.aiCustomSystemPrompt = 'local change';
    prefs.ttsRate = 1.3;
    acknowledge(monitor.afterPull(later, later, keys));
    await tester.pump(delay);
    expect(calls, 1);
    expect(monitor.pendingChanges.value.keys, contains(SyncV2Module.settings));
    monitor.stop();
  });

  testWidgets('typing coalesces, pause and manual success cancel duplicates',
      (tester) async {
    watch();
    for (final draft in ['a', 'ab', 'abc']) {
      prefs.aiCustomSystemPrompt = draft;
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 0);
    }
    await tester.pump(const Duration(seconds: 2));
    expect(calls, 1);
    acknowledge();
    prefs.aiCustomSystemPrompt = 'another edit';
    expect(monitor.capture().hasChanges, true);
    acknowledge();
    await tester.pump(delay);
    expect(calls, 1);
    prefs.ttsVolume = 0.1;
    await prefs.prefs.setString('deviceOnlyPreference', 'local');
    await prefs.prefs.setString('aiConfig_test', 'private');
    await tester.pump(delay);
    expect(monitor.capture().hasChanges, false);
    expect(calls, 1);
    monitor.stop();
  });

  testWidgets('pending local edits during a PUT schedule a follow-up',
      (tester) async {
    watch();
    prefs.ttsRate = 1.2;
    final uploading = monitor.capture();
    prefs.ttsRate = 1.5;
    acknowledge(uploading);
    await tester.pump(delay);
    expect(calls, 1);
    expect(monitor.capture().hasChanges, true);
    acknowledge();
    await tester.pump(delay);
    expect(calls, 1);
    expect(monitor.capture().hasChanges, false);
    monitor.stop();
  });

  testWidgets(
      'provider defaults and routes notify without exposing credentials',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final providers = container.read(aiProvidersProvider.notifier);
    watch();
    providers.addProvider(const AiProvider(
        id: 'custom',
        title: 'Custom',
        url: 'https://example.test/ai',
        protocol: AiProtocol.openai,
        model: 'one'));
    await tester.pump(delay);
    expect(calls, 1);
    acknowledge();
    await tester.pump(delay);
    final service = container.read(aiProvidersProvider).single;
    providers.updateProvider(service
        .copyWith(apiKeys: const [AiApiKey(id: 'secret', key: 'local-only')]));
    await tester.pump(delay);
    expect(calls, 1);
    expect(monitor.capture().hasChanges, false);
    await setAiRoute(AiScenario.followUp,
        AiRoute(providerId: service.id, model: 'local-only'));
    await tester.pump(delay);
    expect(calls, 1);
    await setAiRoute(
        AiScenario.ocr, AiRoute(providerId: service.id, model: 'one'));
    await tester.pump(delay);
    expect(calls, 2);
    acknowledge();
    await tester.pump(delay);
    await setScenarioEffort(AiScenario.ocr, AiReasoningEffort.high);
    await tester.pump(delay);
    expect(calls, 3);
    monitor.stop();
  });

  testWidgets(
      'direct store changes debounce and disabled definitions stay local',
      (tester) async {
    final scope = ReadingData.account!;
    await ReadingData.roles.enable(scope, false);
    for (final kind in [
      ReadingData.skills,
      ReadingData.replacements,
      ReadingData.memories
    ]) {
      await kind.enable(scope, true);
    }
    watch();
    await CompanionCatalog.save(
        skill: false, draft: (name: 'Local role', body: 'private'));
    await tester.pump(delay);
    expect(calls, 0);
    await CompanionCatalog.save(
        skill: true, draft: (name: 'Method', body: 'new method'));
    await tester.pump(delay);
    expect(calls, 1);
    acknowledge();
    await tester.pump(delay);
    await TextReplacement.save([const TextReplacement('a', 'b', book: null)]);
    await tester.pump(delay);
    expect(calls, 2);
    acknowledge();
    await tester.pump(delay);
    await const PersonalMemory('12', 'memory', [], false, null).save();
    await tester.pump(delay);
    expect(calls, 3);
    acknowledge();
    await tester.pump(delay);
    await CompanionCatalog.delete(CompanionCatalog.items(skill: true).single);
    await ReadingData.skills.enable(scope, false);
    await tester.pump(delay);
    expect(calls, 3);
    expect(monitor.capture().hasChanges, false);
    monitor.stop();
  });

  testWidgets('a timer and a late success cannot cross accounts',
      (tester) async {
    await switchTo(other);
    prefs.syncGeneralSettings = true;
    acknowledge();
    await switchTo(account);
    watch();
    prefs.aiCustomSystemPrompt = 'changed under A';
    final uploading = monitor.capture();
    await switchTo(other);
    prefs.autoSync = false;
    prefs.aiCustomSystemPrompt = 'separate change under B';
    acknowledge(uploading);
    await tester.pump(delay);
    expect(calls, 0);
    expect(monitor.capture().hasChanges, true);
    await switchTo(account);
    expect(monitor.capture().hasChanges, true);
    prefs.aiCustomSystemPrompt = 'later edit';
    prefs.autoSync = false;
    await tester.pump(delay);
    expect(calls, 0);
    prefs.autoSync = true;
    prefs.aiCustomSystemPrompt = 'last edit';
    prefs.saveCloudSyncEnabled(false);
    await tester.pump(delay);
    expect(calls, 0);
    monitor.stop();
  });

  testWidgets('a failed module stays pending without a timer retry loop',
      (tester) async {
    watch();
    prefs.aiCustomSystemPrompt = 'pending';
    await tester.pump(delay);
    expect(calls, 1);
    monitor.published(monitor.capture(), {
      SyncV2Module.settings: SyncV2Status.failed,
    });
    prefs.lastUploadBookDate = DateTime.now();
    await tester.pump(delay);
    expect(calls, 1);
    expect(monitor.capture().hasChanges, true);
    monitor.stop();
  });
  testWidgets(
      'manual mode reports actual edits without a cold-start badge or automatic upload',
      (tester) async {
    prefs.autoSync = false;
    monitor.start(() => calls++);
    expect(monitor.capture().hasChanges, isTrue);
    expect(monitor.pendingChanges.value, isEmpty);
    prefs.aiCustomSystemPrompt = 'local edit';
    await tester.pump(delay);
    expect(calls, 0);
    expect(monitor.pendingChanges.value.keys, [SyncV2Module.settings]);
    final uploading = monitor.capture();
    prefs.aiCustomSystemPrompt = 'newer edit';
    acknowledge(uploading);
    expect(monitor.pendingChanges.value.keys, [SyncV2Module.settings]);
    acknowledge();
    expect(monitor.pendingChanges.value, isEmpty);
    prefs.aiCustomSystemPrompt = 'another edit';
    monitor.refreshPendingChanges();
    expect(monitor.pendingChanges.value.keys, [SyncV2Module.settings]);
    await switchTo(other);
    expect(monitor.pendingChanges.value, isEmpty);
    await tester.pump(delay);
    expect(calls, 0);
    monitor.stop();
  });
}
