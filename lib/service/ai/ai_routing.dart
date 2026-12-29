import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_key_rotator.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_sync_core/model_generation.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'cloud_ai.dart';
export 'cloud_ai.dart';

enum AiScenario { chat, inline, translate, ocr, title, followUp }

// Missing keys preserve existing installations. A null value is an explicit
// stop and must not revive an old local choice. Legacy hints are ignored.
bool cloudTaskManaged(String name) {
  final defaults = CloudAi.selected?['taskDefaults'];
  return defaults is Map && defaults.containsKey(name);
}

AiRoute? cloudOptionalRoute(String name) {
  if (!CloudAi.connected) return null;
  final choices = CloudAi.selected?['taskDefaults'];
  if (choices is! Map) return null;
  if (choices[name] case {'id': String id, 'model': String model}) {
    final list = CloudAi.providers();
    if (list == null) return null;
    final choice = AiRoute(providerId: id, model: model);
    final provider = resolveAiProvider(list, AiScenario.chat, override: choice);
    if (provider != null && CloudAi.available(provider)) return choice;
  }
  return null;
}

AiReasoningEffort cloudOptionalEffort(String name) {
  final choices = CloudAi.selected?['taskDefaults'];
  return choices is Map && choices[name] is Map
      ? AiReasoningEffort.fromCode(choices[name]['effort'] as String?)
      : AiReasoningEffort.auto;
}

// A synced default is a choice, not a declaration that the model exists in
// this device's catalog. Never add it to AiProvider.availableModels implicitly.
String defaultAiModel(AiProvider provider) {
  if (CloudAi.isVirtual(provider)) return provider.model;
  final selection = Prefs().prefs.get('$aiDefaultModelPrefix${provider.id}');
  return selection is String ? selection.trim() : provider.model.trim();
}

class AiRoute {
  const AiRoute({required this.providerId, required this.model, this.endpoint});

  final String providerId;
  final String model;

  // A chat pin must stay on the same endpoint and resolved protocol. The
  // catalog still identifies its rows by (providerId, model), so a moved
  // provider can be selected again explicitly.
  final String? endpoint;

  AiRoute bind(List<AiProvider> providers) {
    final provider = providers.where((p) => p.id == providerId).firstOrNull;
    if (provider == null || !provider.availableModels.contains(model)) {
      return this;
    }
    return AiRoute(
        providerId: providerId,
        model: model,
        endpoint: modelEndpoint(provider, model));
  }

  Map<String, String> toJson() => {'providerId': providerId, 'model': model};

  Map<String, String> localSelection(List<AiProvider> providers) => {
        ...toJson(),
        if ((endpoint ?? bind(providers).endpoint) case final tag?)
          'endpoint': tag,
      };

  @override
  bool operator ==(Object other) =>
      other is AiRoute &&
      other.providerId == providerId &&
      other.model == model;

  @override
  int get hashCode => Object.hash(providerId, model);
}

/// Same opaque tag as Anx Cloud. A revision of an unrelated task may
/// change the virtual URL, but it does not change this model's destination.
String? modelEndpoint(AiProvider provider, String model) {
  Object? address = provider.url;
  if (CloudAi.isVirtual(provider)) {
    final rows = CloudAi.selected?['providers'];
    if (rows is! List) return null;
    address = rows
        .whereType<Map>()
        .where((row) => row['id'] == provider.id)
        .firstOrNull?['baseUrl'];
  }
  if (address is! String || address.isEmpty) return null;
  final tag = sha256.convert(utf8.encode(jsonEncode([provider.id, address])));
  return '$tag:${CloudAi.wireProtocol(provider.protocolFor(model))}';
}

/// Include the service only when a model name is ambiguous. Equal service
/// names need the host, or finally the service ID when hosts also coincide.
String aiModelLabel(
    Iterable<AiProvider> providers, AiProvider provider, String model) {
  final sameModel = providers.where((p) =>
      p.enabled && p.id != provider.id && p.availableModels.contains(model));
  if (sameModel.isEmpty) return model;
  var label = provider.title;
  final sameTitle = sameModel.where((p) => p.title == provider.title);
  if (sameTitle.isNotEmpty) {
    final host = Uri.tryParse(provider.url)?.host;
    final distinct = host != null &&
        host.isNotEmpty &&
        sameTitle.every((p) => Uri.tryParse(p.url)?.host != host);
    label = '$label · ${distinct ? host : provider.id}';
  }
  return '$label · $model';
}

// A separate follow-up model sends a second request after each reply.
// Selecting that destination is a per-device decision.
String _key(AiScenario scenario) => scenario == AiScenario.followUp
    ? CloudAi.scopedKey('localChatScene.followUpRoute')
    : 'aiRoute_${scenario.name}';

// Keep the synced route shape compatible with older clients. A destination
// confirmed on this device is valid only for this exact scene and model.
String _confirmedTarget(AiScenario scenario) =>
    CloudAi.scopedKey('localChatScene.${scenario.name}.target');

String _enabledKey(AiScenario scenario) => scenario == AiScenario.followUp
    ? 'aiShowFollowUpSuggestions'
    : 'localChatScene.${scenario.name}';

bool isAiScenarioEnabled(AiScenario scenario) =>
    Prefs().prefs.getBool(_enabledKey(scenario)) ?? true;

Future<bool> setAiScenarioEnabled(AiScenario scenario, bool enabled) =>
    Prefs().prefs.setBool(_enabledKey(scenario), enabled);

// Store independently of the model so a scene can inherit the default model
// and still request a different effort. Empty resets are synced to other devices.
String _effortKey(AiScenario scenario) =>
    CloudAi.scopedKey('aiEffort_${scenario.name}');

bool cloudManagedScene(AiScenario scenario) =>
    scenario != AiScenario.followUp && CloudAi.active;

bool get automaticAiTitles =>
    Prefs().prefs.getBool(CloudAi.scopedKey('autoChatTitles')) ?? false;

set automaticAiTitles(bool enabled) {
  if (CloudAi.active) {
    Prefs().prefs.setBool(CloudAi.scopedKey('autoChatTitles'), enabled);
  } else {
    Prefs().autoChatTitles = enabled;
  }
}

AiReasoningEffort? getScenarioEffort(AiScenario scenario) {
  if (scenario == AiScenario.followUp && cloudTaskManaged('followUp')) {
    return getAiRoute(scenario) == null
        ? null
        : cloudOptionalEffort('followUp');
  }
  final levels = CloudAi.selected?['efforts'];
  final raw = cloudManagedScene(scenario)
      ? (levels is Map ? levels[scenario.name] : null)
      : Prefs().prefs.get(_effortKey(scenario));
  return AiReasoningEffort.values.where((e) => e.code == raw).firstOrNull;
}

Future<void> setScenarioEffort(
    AiScenario scenario, AiReasoningEffort? effort) async {
  if (cloudManagedScene(scenario) ||
      (scenario == AiScenario.followUp && cloudTaskManaged('followUp'))) {
    return;
  }
  await Prefs().prefs.setString(_effortKey(scenario), effort?.code ?? '');
  if (!CloudAi.active) SyncDirtyTracker.instance.scheduleSettingsCheck();
}

AiRoute? getAiRoute(AiScenario scenario) {
  if (cloudManagedScene(scenario)) {
    final ai = CloudAi.selected!;
    final routes = ai['routes'];
    final scenes = ai['scenes'];
    final source =
        routes is Map && routes.containsKey(scenario.name) ? routes : scenes;
    if (source is! Map || !source.containsKey(scenario.name)) return null;
    if (source[scenario.name] case {'id': String id, 'model': String model}
        when id.isNotEmpty && model.isNotEmpty) {
      return AiRoute(providerId: id, model: model);
    }
    // A missing model or disabled explicit scene must stay unavailable.
    return const AiRoute(providerId: '', model: '');
  }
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
  if (scenario == AiScenario.followUp && raw == 'default') {
    return cloudOptionalRoute('followUp') ??
        const AiRoute(providerId: '', model: '');
  }
  if (raw is String) {
    try {
      final value = jsonDecode(raw);
      if (value case {'providerId': String id, 'model': String model}) {
        if (id.isNotEmpty && model.isNotEmpty) {
          if (scenario == AiScenario.followUp && cloudTaskManaged('followUp')) {
            return cloudOptionalRoute('followUp') ??
                const AiRoute(providerId: '', model: '');
          }
          final saved = Prefs().prefs.get(_confirmedTarget(scenario));
          if (saved is String) {
            if (jsonDecode(saved)
                case {
                  'providerId': String service,
                  'model': String name,
                  'endpoint': String endpoint
                } when service == id && name == model) {
              return AiRoute(providerId: id, model: model, endpoint: endpoint);
            }
          }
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
  if (cloudManagedScene(scenario)) return;
  final prefs = Prefs().prefs;
  final shared =
      scenario == AiScenario.followUp && cloudTaskManaged('followUp');
  await Future.wait([
    if (!shared && route?.endpoint != null)
      prefs.setString(
          _confirmedTarget(scenario),
          jsonEncode({
            ...route!.toJson(),
            'endpoint': route.endpoint,
          }))
    else
      prefs.remove(_confirmedTarget(scenario)),
    prefs.setString(
      _key(scenario),
      route == null
          ? ''
          : shared
              ? 'default'
              : jsonEncode(route.toJson()),
    ),
  ]);
  if (!CloudAi.active) SyncDirtyTracker.instance.scheduleSettingsCheck();
}

bool supportsScenarioEffort(
    AiScenario scenario, AiProvider provider, String model) {
  return supportsModelEffort(
      CloudAi.wireProtocol(provider.protocolFor(model)), model);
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

String aiScenarioLabel(L10n l, AiScenario scenario) => switch (scenario) {
      AiScenario.chat => l.aiChat,
      AiScenario.inline => l.aiSceneThought,
      AiScenario.translate => l.aiSceneTranslation,
      AiScenario.ocr => l.aiSceneOcr,
      AiScenario.title => l.aiTitleScene,
      AiScenario.followUp => l.aiFollowUpSuggestionsToggle,
    };

/// Keep even a missing choice so diagnostics and settings describe the exact
/// destination the request would have used. Only a fresh install may infer it.
AiRoute aiDestination(List<AiProvider> providers, AiScenario scenario,
    {AiRoute? route}) {
  final choice = route ?? getAiRoute(scenario);
  final prefs = Prefs();
  final cloud = CloudAi.active;
  final id = choice?.providerId ??
      (cloud ? CloudAi.defaultId : prefs.selectedAiService);
  var provider = providers.where((p) => p.id == id).firstOrNull;
  if (provider == null &&
      !cloud &&
      choice == null &&
      !prefs.prefs.containsKey('selectedAiService')) {
    provider = providers.where((p) => p.enabled).firstOrNull;
  }
  return AiRoute(
      providerId: provider?.id ?? id,
      endpoint: choice?.endpoint,
      model: choice != null && choice.model.isNotEmpty
          ? choice.model.trim()
          : provider == null
              ? ''
              : defaultAiModel(provider));
}

/// Older keys may be assigned a fresh ID each time preferences are read.
/// Compare the destination and usable credentials, not incidental metadata.
bool sameAiDestination(AiProvider? current, AiProvider expected) =>
    current != null &&
    current.id == expected.id &&
    current.url == expected.url &&
    current.enabled == expected.enabled &&
    current.protocol == expected.protocol &&
    current.model == expected.model &&
    current.reasoningEffort == expected.reasoningEffort &&
    current.keyIndex == expected.keyIndex &&
    listEquals(AiKeyRotator.getEnabledKeys(current),
        AiKeyRotator.getEnabledKeys(expected));

String? aiModelIssue(L10n l, AiProvider? provider, String model) {
  if (provider == null) return l.aiSceneUnavailable;
  if (!provider.enabled) return l.aiSceneDisabled;
  if (!provider.availableModels.contains(model)) return l.aiSceneUnavailable;
  if (CloudAi.isVirtual(provider) || CloudAi.active) {
    if (CloudAi.changed) return l.cloudServicesChanged;
    if (!CloudAi.connected) return l.cloudServicesFailed;
    return CloudAi.available(provider.copyWith(model: model))
        ? null
        : l.aiSceneUnavailable;
  }
  if (!provider.hasValidKey) return l.settingsAiProviderNoValidKeys;
  if (provider.url.trim().isEmpty) return l.aiCatalogMissing;
  if (!validServiceAddress(provider.url)) return l.serviceEndpointInvalid;
  return null;
}

String? aiScenarioIssue(L10n l, List<AiProvider> providers, AiScenario scenario,
    {AiRoute? route}) {
  final label = aiScenarioLabel(l, scenario);
  if (!isAiScenarioEnabled(scenario)) return '$label · ${l.aiSceneOff}';
  final selected = aiDestination(providers, scenario, route: route);
  final provider =
      providers.where((p) => p.id == selected.providerId).firstOrNull;
  final issue = selected.endpoint != null &&
          provider != null &&
          provider.availableModels.contains(selected.model) &&
          modelEndpoint(provider, selected.model) != selected.endpoint
      ? l.aiSessionTargetChanged
      : aiModelIssue(l, provider, selected.model);
  if (issue == null) return null;
  final noSelection = route == null &&
      getAiRoute(scenario) == null &&
      !Prefs().prefs.containsKey('selectedAiService') &&
      provider == null;
  return [
    label,
    if (!noSelection && selected.providerId.isNotEmpty)
      provider?.title ?? selected.providerId,
    if (selected.model.isNotEmpty) selected.model,
    if (noSelection) l.aiSceneNoModels else issue,
  ].join(' · ');
}

AiProvider? resolveAiProvider(
  List<AiProvider> providers,
  AiScenario scenario, {
  AiRoute? override,
}) {
  final target = aiDestination(providers, scenario, route: override);
  final provider =
      providers.where((p) => p.id == target.providerId).firstOrNull;
  if (provider == null || !provider.enabled || provider.id.isEmpty) return null;
  if (CloudAi.isVirtual(provider) != CloudAi.active) return null;
  final model = target.model;
  if (!provider.availableModels.contains(model)) return null;
  if (target.endpoint != null &&
      modelEndpoint(provider, model) != target.endpoint) {
    return null;
  }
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
