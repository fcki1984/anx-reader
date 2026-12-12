import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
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
  if (!Prefs().prefs.containsKey('aiProviders')) {
    return _initializeDefaultProviders();
  }
  final providers = Prefs()
      .getAiProviders()
      .map(_decodeProvider)
      .whereType<AiProvider>()
      .toList();
  _pinLegacyRoutes(providers);
  return providers;
}

void _pinLegacyRoutes(List<AiProvider> providers) {
  for (final scenario in [AiScenario.ocr, AiScenario.translate]) {
    final route = getAiRoute(scenario);
    if (route == null || route.providerId.isEmpty || route.model.isNotEmpty)
      continue;
    final provider =
        providers.where((p) => p.id == route.providerId).firstOrNull;
    if (provider != null && provider.model.trim().isNotEmpty) {
      setAiRoute(scenario,
          AiRoute(providerId: provider.id, model: provider.model.trim()));
    }
  }
}

List<AiProvider> _initializeDefaultProviders() {
  final defaultServices = buildDefaultAiServices();
  final now = DateTime.now();

  final providers = defaultServices.map((option) {
    // Try to migrate from old config
    Map<String, String> oldConfig;
    try {
      oldConfig = Prefs().getAiConfig(option.identifier);
    } catch (_) {
      oldConfig = {};
    }
    final url = oldConfig['url'] ?? option.defaultUrl;
    final model = oldConfig['model'] ?? option.defaultModel;
    final apiKey = oldConfig['api_key'] ?? option.defaultApiKey;

    // Determine protocol from identifier
    AiProtocol protocol;
    switch (option.identifier) {
      case 'claude':
        protocol = AiProtocol.claude;
        break;
      case 'gemini':
        protocol = AiProtocol.gemini;
        break;
      default:
        protocol = AiProtocol.openai;
    }

    return AiProvider(
      id: option.identifier,
      title: option.title,
      logoAsset: option.logo,
      url: url,
      protocol: protocol,
      enabled: true,
      isBuiltin: true,
      apiKeys: apiKey.isNotEmpty && apiKey != 'YOUR_API_KEY'
          ? [
              AiApiKey(
                id: const Uuid().v4(),
                key: apiKey,
                enabled: true,
                createdAt: now,
              )
            ]
          : [],
      model: model,
      keyIndex: 0,
      createdAt: now,
      updatedAt: now,
    );
  }).toList();

  // Save to storage
  Prefs().saveAiProviders(providers);

  _pinLegacyRoutes(providers);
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
