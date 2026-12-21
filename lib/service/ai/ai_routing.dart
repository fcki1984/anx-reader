import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';

enum AiScenario { chat, inline, translate, ocr, title, followUp }

// A synced default is a choice, not a declaration that the model exists in
// this device's catalog. Never add it to AiProvider.availableModels implicitly.
String defaultAiModel(AiProvider provider) {
  final selection = Prefs().prefs.get('$aiDefaultModelPrefix${provider.id}');
  return selection is String ? selection.trim() : provider.model.trim();
}

class AiRoute {
  const AiRoute({required this.providerId, required this.model});

  final String providerId;
  final String model;

  Map<String, String> toJson() => {'providerId': providerId, 'model': model};

  @override
  bool operator ==(Object other) =>
      other is AiRoute &&
      other.providerId == providerId &&
      other.model == model;

  @override
  int get hashCode => Object.hash(providerId, model);
}

// A separate follow-up model sends a second request after each reply.
// Selecting that destination is a per-device decision.
String _key(AiScenario scenario) => scenario == AiScenario.followUp
    ? 'localChatScene.followUpRoute'
    : 'aiRoute_${scenario.name}';

String _enabledKey(AiScenario scenario) => scenario == AiScenario.followUp
    ? 'aiShowFollowUpSuggestions'
    : 'localChatScene.${scenario.name}';

bool isAiScenarioEnabled(AiScenario scenario) =>
    Prefs().prefs.getBool(_enabledKey(scenario)) ?? true;

Future<bool> setAiScenarioEnabled(AiScenario scenario, bool enabled) =>
    Prefs().prefs.setBool(_enabledKey(scenario), enabled);

// Store independently of the model so a scene can inherit the default model
// and still request a different effort. Empty resets are synced to other devices.
String _effortKey(AiScenario scenario) => 'aiEffort_${scenario.name}';

AiReasoningEffort? getScenarioEffort(AiScenario scenario) {
  final raw = Prefs().prefs.get(_effortKey(scenario));
  return AiReasoningEffort.values.where((e) => e.code == raw).firstOrNull;
}

Future<void> setScenarioEffort(
    AiScenario scenario, AiReasoningEffort? effort) async {
  await Prefs().prefs.setString(_effortKey(scenario), effort?.code ?? '');
  SyncDirtyTracker.instance.scheduleSettingsCheck();
}

AiRoute? getAiRoute(AiScenario scenario) {
  final raw = Prefs().prefs.get(_key(scenario));
  if (raw == null) {
    final legacyId = switch (scenario) {
      AiScenario.translate => Prefs().aiTranslateProviderId,
      AiScenario.ocr => Prefs().aiVisionProviderId,
      _ => null,
    };
    if (legacyId == null) return null;
    // Older versions only stored the service. Keep that selection even
    // when a device hasn't received the corresponding credentials yet.
    return AiRoute(providerId: legacyId, model: '');
  }
  if (raw == '') return null;
  if (raw is String) {
    try {
      final value = jsonDecode(raw);
      if (value case {'providerId': String id, 'model': String model}) {
        if (id.isNotEmpty && model.isNotEmpty) {
          return AiRoute(providerId: id, model: model);
        }
      }
    } on FormatException {
      // An unreadable explicit choice must not redirect a request.
    }
  }
  return const AiRoute(providerId: '', model: '');
}

Future<void> setAiRoute(AiScenario scenario, AiRoute? route) async {
  await Prefs().prefs.setString(
        _key(scenario),
        route == null ? '' : jsonEncode(route.toJson()),
      );
  SyncDirtyTracker.instance.scheduleSettingsCheck();
}

// Compatible gateways can expose arbitrary model aliases. Hide the control
// for known non-reasoning families, and let unknown aliases opt in explicitly.
final _withoutEffort = RegExp(
  r'^(?:openai/)?(?:gpt-3\.5|gpt-4(?:o|\.1|\.5)?|text-embedding|o1-(?:mini|preview))(?:-|$)',
  caseSensitive: false,
);

bool supportsScenarioEffort(
    AiScenario scenario, AiProvider provider, String model) {
  if (model.trim().isEmpty) return false;
  final protocol = provider.protocolFor(model);
  return (protocol == AiProtocol.openai || protocol == AiProtocol.responses) &&
      !_withoutEffort.hasMatch(model.trim());
}

/// Pin the old effective effort before a later model or default change can
/// alter it. Explicit Auto is a real choice. A title following the current
/// conversation has no single legacy provider to pin until a model is chosen.
void migrateScenarioEfforts(List<AiProvider> providers) {
  if (!providers.any((p) => p.reasoningEffort != AiReasoningEffort.auto)) {
    return;
  }
  for (final scenario in AiScenario.values) {
    if (scenario == AiScenario.followUp ||
        getScenarioEffort(scenario) != null ||
        (scenario == AiScenario.title && getAiRoute(scenario) == null)) {
      continue;
    }
    final provider = resolveAiProvider(providers, scenario);
    if (provider != null) {
      final original = providers.firstWhere((p) => p.id == provider.id);
      if (original.reasoningEffort != AiReasoningEffort.auto &&
          supportsScenarioEffort(scenario, provider, provider.model)) {
        setScenarioEffort(scenario, original.reasoningEffort);
      }
    }
  }
}

AiProvider? resolveAiProvider(
  List<AiProvider> providers,
  AiScenario scenario, {
  AiRoute? override,
}) {
  final route = override ?? getAiRoute(scenario);
  final prefs = Prefs();
  final id = route?.providerId ?? prefs.selectedAiService;
  if (id.isEmpty) return null;
  var provider = providers.where((p) => p.id == id).firstOrNull;
  if (provider == null &&
      route == null &&
      !prefs.prefs.containsKey('selectedAiService')) {
    provider = providers.where((p) => p.enabled).firstOrNull;
  }
  if (provider == null || !provider.enabled) return null;
  final model = route == null || route.model.isEmpty
      ? defaultAiModel(provider)
      : route.model.trim();
  if (!provider.availableModels.contains(model)) return null;
  final protocol = provider.protocolFor(model);
  final supportsEffort = supportsScenarioEffort(scenario, provider, model);
  return provider.copyWith(
    model: model,
    protocol: protocol,
    reasoningEffort: supportsEffort
        ? getScenarioEffort(scenario) ?? AiReasoningEffort.auto
        : AiReasoningEffort.auto,
  );
}
