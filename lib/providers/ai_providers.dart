import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

part 'ai_providers.g.dart';

AiProvider? _decodeProvider(Object? entry) {
  try {
    final provider = AiProvider.fromJson(entry as Map<String, dynamic>);
    return provider.id.isEmpty ? null : provider;
  } catch (_) {
    return null;
  }
}

/// Read a stored or incoming list without changing preferences. Historical
/// installers seeded fixed vendor IDs. A user-added preset always has a UUID.
List<AiProvider> effectiveAiProviders(Iterable<dynamic> entries) {
  final defaults = {
    for (final option in buildDefaultAiServices()) option.identifier: option,
  };
  final result = <AiProvider>[];
  for (final entry in entries) {
    final provider = entry is AiProvider ? entry : _decodeProvider(entry);
    if (provider == null || provider.id.trim().isEmpty) continue;
    final option = defaults[provider.id];
    if (option == null) {
      result.add(provider);
      continue;
    }
    final keys = provider.apiKeys
        .where((item) =>
            item.key.trim().isNotEmpty &&
            item.key.trim() != option.defaultApiKey)
        .toList();
    if (keys.isEmpty && _isLegacyPlaceholder(provider, option)) continue;
    result.add(keys.length == provider.apiKeys.length
        ? provider
        : provider.copyWith(apiKeys: keys));
  }
  return result;
}

bool _isLegacyPlaceholder(AiProvider provider, AiServiceOption option) {
  // A stale scene reference, timestamp, enable switch or the old editor
  // materializing [model] as [models] doesn't configure a connection.
  if (provider.modelProtocols.isNotEmpty ||
      provider.modelContextLimits.isNotEmpty ||
      provider.reasoningEffort != AiReasoningEffort.auto ||
      provider.protocol != option.template.protocol) {
    return false;
  }

  final titles = {option.title.toLowerCase()};
  final models = {option.defaultModel};
  final urls = {option.defaultUrl};
  // Both store variants used the fixed openai ID. Older Gemini builds
  // used its Chat Completions endpoint before switching to the native API.
  if (provider.id == 'openai') {
    titles.addAll(['openai', '通用']);
    models.addAll(['gpt-4o-mini', 'qwen-long']);
    urls.addAll([
      'https://api.openai.com/v1/chat/completions',
      'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions',
    ]);
  } else if (provider.id == 'gemini') {
    models.add('gemini-2.0-flash');
    urls.add(
        'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions');
  }
  final title = provider.title.trim().toLowerCase();
  final url = provider.url.trim().replaceFirst(RegExp(r'/+$'), '');
  return (title.isEmpty || titles.contains(title)) &&
      (url.isEmpty ||
          urls.any((value) =>
              value == url ||
              value.replaceFirst(
                      RegExp(r'/(chat/completions|messages)$'), '') ==
                  url)) &&
      provider.availableModels.every(models.contains);
}

/// Both background tasks and the settings screen use the same migration.
List<AiProvider> loadAiProviders() {
  final cloud = CloudAi.providers();
  if (cloud != null) return cloud;
  final prefs = Prefs();
  final legacy = !prefs.prefs.containsKey('aiProviders');
  final providers = effectiveAiProviders(legacy
      ? _readLegacyProviders(buildDefaultAiServices())
      : prefs.getAiProviders());
  // An empty local list blocks credential bootstrap during sync. Only persist
  // a migration when there was actually something to migrate.
  if (legacy && providers.isNotEmpty) prefs.saveAiProviders(providers);
  _pinLegacyRoutes(providers);
  migrateScenarioEfforts(providers);
  return providers;
}

void _pinLegacyRoutes(List<AiProvider> providers) {
  for (final scenario in [AiScenario.ocr, AiScenario.translate]) {
    final route = getAiRoute(scenario);
    if (route == null || route.providerId.isEmpty || route.model.isNotEmpty) {
      continue;
    }
    final provider =
        providers.where((p) => p.id == route.providerId).firstOrNull;
    if (provider != null && defaultAiModel(provider).isNotEmpty) {
      setAiRoute(scenario,
          AiRoute(providerId: provider.id, model: defaultAiModel(provider)));
    }
  }
}

List<AiProvider> _readLegacyProviders(List<AiServiceOption> defaults) {
  final providers = <AiProvider>[];
  final now = DateTime.now();
  for (final option in defaults) {
    Map<String, String> old;
    try {
      old = Prefs().getAiConfig(option.identifier);
    } catch (_) {
      continue;
    }
    if (old.isEmpty) continue;
    final key = old['api_key']?.trim() ?? '';
    providers.add(option.template.copyWith(
      isBuiltin: true,
      url: old['url'] ?? option.defaultUrl,
      model: old['model'] ?? option.defaultModel,
      reasoningEffort: AiReasoningEffort.fromCode(old['reasoning_effort']),
      apiKeys: [
        if (key.isNotEmpty && key != option.defaultApiKey)
          AiApiKey(id: const Uuid().v4(), key: key, createdAt: now),
      ],
      createdAt: now,
      updatedAt: now,
    ));
  }
  return providers;
}

@Riverpod(keepAlive: true)
class AiProviders extends _$AiProviders {
  @override
  List<AiProvider> build() {
    void refreshCatalog() => ref.invalidateSelf();
    CloudServiceProfile.changes.addListener(refreshCatalog);
    ref.onDispose(
        () => CloudServiceProfile.changes.removeListener(refreshCatalog));
    return loadAiProviders();
  }

  void _requireLocal() {
    if (CloudAi.active || state.any(CloudAi.isVirtual)) {
      throw StateError('Cloud providers are read-only');
    }
  }

  void _save(List<AiProvider> providers) {
    _requireLocal();
    if (providers.any(CloudAi.isVirtual)) {
      throw StateError('Cannot store a cloud provider');
    }
    // Preserve malformed records locally. Never silently replace a broken
    // top-level value with defaults or revive an old aiConfig_* credential.
    final prefs = Prefs();
    final raw = prefs.prefs.get('aiProviders');
    final List<dynamic> original;
    try {
      original = raw == null ? [] : jsonDecode(raw as String) as List;
    } catch (_) {
      throw const FormatException('Cannot edit unreadable AI provider data');
    }
    // A provider or its last key can be deleted while offline, even before
    // this device has ever participated in settings sync.
    final removed = <String>{
      for (final old in state)
        if (!providers.any((p) =>
            p.id == old.id && (old.apiKeys.isEmpty || p.apiKeys.isNotEmpty)))
          old.id,
    };
    // A user adding a new key explicitly reverses their previous removal.
    // Merely importing another account's credentials does not.
    final previouslyRemoved = prefs.removedAiProviders;
    final restored = <String>{
      for (final provider in providers)
        if (previouslyRemoved.contains(provider.id) &&
            provider.apiKeys.any((key) => !state.any((old) =>
                old.id == provider.id &&
                old.apiKeys.any((item) => item.key == key.key))))
          provider.id,
    };
    if (removed.isNotEmpty || restored.isNotEmpty) {
      prefs.recordRemovedAiProviders(removed, restored: restored);
    }
    prefs.prefs.setString(
        'aiProviders',
        jsonEncode([
          ...providers,
          ...original.where((value) => _decodeProvider(value) == null),
        ]));
    state = effectiveAiProviders(providers);
    SyncDirtyTracker.instance.scheduleSettingsCheck();
  }

  AiProvider? getSelectedProvider() {
    if (CloudAi.active) return getProviderById(CloudAi.defaultId);
    final id = Prefs().selectedAiService;
    return getProviderById(id) ??
        (Prefs().prefs.containsKey('selectedAiService')
            ? null
            : state.where((p) => p.enabled).firstOrNull);
  }

  /// Get a provider by its id, returns null if not found
  AiProvider? getProviderById(String id) {
    try {
      return state.firstWhere((p) => p.id == id);
    } catch (_) {
      return null;
    }
  }

  /// Set the selected provider
  void setSelectedProvider(String providerId) {
    _requireLocal();
    Prefs().selectedAiService = providerId;
    ref.notifyListeners();
  }

  /// Add a new custom provider
  String addProvider(AiProvider provider) {
    final now = DateTime.now();
    final newProvider = provider.copyWith(
      id: const Uuid().v4(),
      createdAt: now,
      updatedAt: now,
    );

    _save([...state, newProvider]);
    return newProvider.id;
  }

  /// Update an existing provider
  void updateProvider(AiProvider provider, {bool? defaultModelChanged}) {
    final changed = defaultModelChanged ??
        (getProviderById(provider.id)?.model != provider.model);
    final now = DateTime.now();
    final updatedProvider = provider.copyWith(updatedAt: now);

    _save([
      for (final p in state)
        if (p.id == provider.id) updatedProvider else p
    ]);
    if (changed) Prefs().useLocalAiDefault(provider.id);
  }

  /// Explicit deletion also applies to configured legacy connections.
  void deleteProvider(String providerId) {
    final previous = getProviderById(providerId);
    if (previous == null) return;
    _pinImplicitDefault(providerId);
    _save(state.where((p) => p.id != providerId).toList());
    for (final model in previous.availableModels) {
      AiContextWindow.saveLocalLimit(providerId, model, null);
    }
    if (Prefs().prefs.containsKey('aiConfig_$providerId')) {
      Prefs().deleteAiConfig(providerId);
    }
  }

  // A previously inferred default must not move to a different site after
  // a disable, deletion or a later addition. Only an explicit choice moves it.
  void _pinImplicitDefault(String id) {
    _requireLocal();
    if (!Prefs().prefs.containsKey('selectedAiService') &&
        getSelectedProvider()?.id == id) {
      Prefs().selectedAiService = id;
    }
  }

  /// Toggle provider enabled state
  void toggleProvider(String providerId, bool enabled) {
    if (!enabled) _pinImplicitDefault(providerId);
    _save([
      for (final p in state)
        if (p.id == providerId) p.copyWith(enabled: enabled) else p
    ]);
  }

  /// Add API key to a provider
  void addApiKey(String providerId, String key, {String? label}) {
    final provider = state.firstWhere((p) => p.id == providerId);
    final newKey = AiApiKey(
      id: const Uuid().v4(),
      key: key,
      enabled: true,
      label: label,
      createdAt: DateTime.now(),
    );

    final updatedProvider = provider.copyWith(
      apiKeys: [...provider.apiKeys, newKey],
      updatedAt: DateTime.now(),
    );

    updateProvider(updatedProvider);
  }

  /// Update an API key
  void updateApiKey(String providerId, String keyId,
      {String? key, String? label, bool? enabled}) {
    final provider = state.firstWhere((p) => p.id == providerId);

    final updatedKeys = provider.apiKeys.map((k) {
      if (k.id == keyId) {
        return AiApiKey(
          id: k.id,
          key: key ?? k.key,
          enabled: enabled ?? k.enabled,
          label: label ?? k.label,
          createdAt: k.createdAt,
        );
      }
      return k;
    }).toList();

    final updatedProvider = provider.copyWith(
      apiKeys: updatedKeys,
      updatedAt: DateTime.now(),
    );

    updateProvider(updatedProvider);
  }

  /// Delete an API key
  void deleteApiKey(String providerId, String keyId) {
    final provider = state.firstWhere((p) => p.id == providerId);

    final updatedProvider = provider.copyWith(
      apiKeys: provider.apiKeys.where((k) => k.id != keyId).toList(),
      updatedAt: DateTime.now(),
    );

    updateProvider(updatedProvider);
  }

  /// Refresh providers (reload from storage)
  void refresh() {
    state = loadAiProviders();
  }
}
