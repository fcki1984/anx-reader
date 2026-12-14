import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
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

/// Both background tasks and the settings screen use the same migration.
List<AiProvider> loadAiProviders() {
  final prefs = Prefs();
  final defaults = buildDefaultAiServices();
  final legacy = !prefs.prefs.containsKey('aiProviders');
  final providers = legacy
      ? _readLegacyProviders(defaults)
      : prefs
          .getAiProviders()
          .map(_decodeProvider)
          .whereType<AiProvider>()
          .toList();
  if (providers.isEmpty) return providers;
  final referenced = {
    prefs.prefs.get('selectedAiService'),
    for (final scenario in AiScenario.values)
      if (scenario != AiScenario.embedding) getAiRoute(scenario)?.providerId,
  };
  providers.removeWhere((provider) {
    if (!provider.isBuiltin || referenced.contains(provider.id)) return false;
    final option =
        defaults.where((o) => o.identifier == provider.id).firstOrNull;
    if (option == null) return false;
    // A changed URL, title, model, key, enable switch or edit date counts as
    // configuration. Only hide exact copies of the old automatic placeholders.
    return provider ==
        option.template.copyWith(
          isBuiltin: true,
          createdAt: provider.createdAt,
          updatedAt: provider.createdAt,
          logoAsset: provider.logoAsset,
        );
  });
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
    if (provider != null && provider.model.trim().isNotEmpty) {
      setAiRoute(scenario,
          AiRoute(providerId: provider.id, model: provider.model.trim()));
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
  List<AiProvider> build() => loadAiProviders();

  void _save(List<AiProvider> providers) {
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
    prefs.prefs.setString(
        'aiProviders',
        jsonEncode([
          ...providers,
          ...original.where((value) => _decodeProvider(value) == null),
        ]));
    state = providers;
  }

  AiProvider? getSelectedProvider() {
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
    Prefs().selectedAiService = providerId;
    ref.notifyListeners();
  }

  /// Add a new custom provider
  void addProvider(AiProvider provider) {
    final now = DateTime.now();
    final newProvider = provider.copyWith(
      id: const Uuid().v4(),
      createdAt: now,
      updatedAt: now,
    );

    _save([...state, newProvider]);
  }

  /// Update an existing provider
  void updateProvider(AiProvider provider) {
    final now = DateTime.now();
    final updatedProvider = provider.copyWith(updatedAt: now);

    _save([
      for (final p in state)
        if (p.id == provider.id) updatedProvider else p
    ]);
  }

  /// Delete a provider (only custom providers can be deleted)
  void deleteProvider(String providerId) {
    final provider = state.firstWhere((p) => p.id == providerId);

    if (provider.isBuiltin) {
      throw Exception('Cannot delete built-in provider');
    }

    _save(state.where((p) => p.id != providerId).toList());

    // If deleted provider was selected, select another
    if (Prefs().selectedAiService == providerId) {
      final enabled = state.where((p) => p.enabled).toList();
      if (enabled.isNotEmpty) {
        setSelectedProvider(enabled.first.id);
      } else {
        Prefs().prefs.remove('selectedAiService');
      }
    }
  }

  /// Toggle provider enabled state
  void toggleProvider(String providerId, bool enabled) {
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
