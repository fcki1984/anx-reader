import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:crypto/crypto.dart';

import '../ai_routing.dart';
import '../session_tools.dart';
import 'search_delegate.dart';

/// Device choices. The globe only gates network access for the current chat.
enum SearchAgent {
  book,
  web;

  String get _key => CloudAi.scopedKey('localChatScene.searchAgent.$name');

  String get task => this == web ? 'webAgent' : 'bookAgent';
  bool get managed => cloudTaskManaged(task);

  AiRoute? get route {
    final raw = Prefs().prefs.get(_key);
    if (raw == 'off') return null;
    if (managed) return cloudOptionalRoute(task);
    if (raw == null) return null;
    if (raw is String) {
      try {
        final value = jsonDecode(raw);
        if (value case {'providerId': String id, 'model': String model}
            when id.trim().isNotEmpty && model.trim().isNotEmpty) {
          return AiRoute(
              providerId: id,
              model: model,
              endpoint: value['endpoint']?.toString());
        }
      } on FormatException {
        // Preserve the distinction between disabled and an invalid choice.
      }
    }
    return const AiRoute(providerId: '', model: '');
  }

  AiProvider? get provider => providerFor(null);

  String? _binding(AiRoute choice) {
    final current =
        loadAiProviders().where((p) => p.id == choice.providerId).firstOrNull;
    if (current == null || !current.availableModels.contains(choice.model)) {
      return null;
    }
    // The virtual URL includes the catalog revision. Compare the underlying
    // endpoint instead so an unrelated default edit keeps this override.
    final address = CloudAi.active
        ? ((CloudAi.selected!['providers'] as List)
            .whereType<Map>()
            .where((p) => p['id'] == current.id)
            .firstOrNull?['baseUrl'])
        : current.url;
    if (address is! String || address.isEmpty) return null;
    return sha256
        .convert(utf8.encode(jsonEncode([
          CloudAi.active,
          address,
          current.protocolFor(choice.model).code,
        ])))
        .toString();
  }

  AiRoute? routeFor(String? sessionId) {
    final raw = SessionTools(sessionId).agentChoice(name);
    if (raw == null) return route;
    if (raw == 'off') return null;
    try {
      if (jsonDecode(raw)
          case {
            'providerId': String id,
            'model': String model,
            'binding': String binding
          }) {
        final choice = AiRoute(providerId: id, model: model);
        if (_binding(choice) == binding) return choice;
      }
    } on FormatException {
      // A stale or corrupted override cannot grant access to another model.
    }
    return const AiRoute(providerId: '', model: '');
  }

  AiProvider? providerFor(String? sessionId) {
    final choice = routeFor(sessionId);
    if (choice == null || choice.model.isEmpty) return null;
    final p =
        resolveAiProvider(loadAiProviders(), AiScenario.chat, override: choice);
    if (p == null ||
        (!CloudAi.isVirtual(p) && !validServiceAddress(p.url)) ||
        !CloudAi.available(p)) {
      return null;
    }
    return p.copyWith(
        reasoningEffort: managed &&
                SessionTools(sessionId).agentChoice(name) == null &&
                supportsScenarioEffort(AiScenario.chat, p, choice.model)
            ? cloudOptionalEffort(task)
            : AiReasoningEffort.auto);
  }

  Future<void> selectFor(String sessionId, AiRoute? value,
      {bool off = false}) async {
    final binding = value == null ? null : _binding(value);
    if (value != null && binding == null) throw StateError('Model unavailable');
    await SessionTools(sessionId).setAgentChoice(
        name,
        off
            ? 'off'
            : value == null
                ? null
                : jsonEncode({...value.toJson(), 'binding': binding}));
  }

  Future<void> select(AiRoute? value) async {
    if (value == route &&
        !managed &&
        (value == null ? !CloudAi.active : provider != null)) {
      return;
    }
    delegates.clearKind(web: this == web);
    if (value == null && CloudAi.active) {
      await Prefs().prefs.setString(_key, 'off');
    } else if (value == null || managed) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs()
          .prefs
          .setString(_key, jsonEncode(value.localSelection(loadAiProviders())));
    }
  }

  static final delegates = SearchDelegate(
      selectedRoute: ({required web}) =>
          (web ? SearchAgent.web : SearchAgent.book).route,
      selectedForChat: (sessionId, web) =>
          (web ? SearchAgent.web : SearchAgent.book).routeFor(sessionId));
}
