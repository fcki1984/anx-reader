import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';

import '../ai_routing.dart';
import 'search_delegate.dart';

/// Device choices. The globe only gates network access for the current chat.
enum SearchAgent {
  book,
  web;

  String get _key => CloudAi.scopedKey('localChatScene.searchAgent.$name');

  AiRoute? get route {
    final raw = Prefs().prefs.get(_key);
    if (raw == null) return null;
    if (raw is String) {
      try {
        if (jsonDecode(raw)
            case {'providerId': String id, 'model': String model}
            when id.trim().isNotEmpty && model.trim().isNotEmpty) {
          return AiRoute(providerId: id, model: model);
        }
      } on FormatException {
        // Preserve the distinction between disabled and an invalid choice.
      }
    }
    return const AiRoute(providerId: '', model: '');
  }

  AiProvider? get provider {
    final choice = route;
    if (choice == null || choice.model.isEmpty) return null;
    final p =
        resolveAiProvider(loadAiProviders(), AiScenario.chat, override: choice);
    if (p == null ||
        (!CloudAi.isVirtual(p) && !validServiceAddress(p.url)) ||
        !CloudAi.available(p)) {
      return null;
    }
    return p.copyWith(reasoningEffort: AiReasoningEffort.auto);
  }

  Future<void> select(AiRoute? value) async {
    if (value == route) return;
    delegates.clearKind(web: this == web);
    if (value == null) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs().prefs.setString(_key, jsonEncode(value.toJson()));
    }
  }

  static final delegates = SearchDelegate(
      selectedRoute: ({required web}) =>
          (web ? SearchAgent.web : SearchAgent.book).route);
}
