import 'package:anx_reader/providers/ai_providers.dart';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:crypto/crypto.dart';

import 'cloud_ai.dart';

/// Retired image routing is consulted only to protect the old destination.
/// Consent stays on this device and cannot transfer to another gateway.
class ChatImageTarget {
  const ChatImageTarget(this.provider);
  final AiProvider provider;

  static final _textOnly = RegExp(
    r'^(?:openai/)?(?:gpt-3\.5-turbo(?:-.*)?|gpt-4(?:-0314|-0613|-32k(?:-\d+)?|-1106-preview|-0125-preview|-turbo-preview)?|text-embedding-.*|o1-(?:mini|preview)(?:-.*)?|o3-mini(?:-.*)?)$',
    caseSensitive: false,
  );
  bool get textOnly => _textOnly.hasMatch(provider.model.trim());

  String get _key {
    final target = jsonEncode([provider.id, provider.url, provider.model]);
    return 'localChatScene.imageConsent.${sha256.convert(utf8.encode(target))}';
  }

  bool get needsConsent {
    final prefs = Prefs().prefs;
    if (prefs.getBool(_key) == true) return false;
    if (CloudAi.isVirtual(provider)) return true;
    if (prefs.get('localChatScene.vision') == false) return true;
    final old = prefs.get('aiRoute_vision');
    if (old == null || old == '') {
      // The former image scene inherited the service default.
      final id = Prefs().selectedAiService;
      final service = loadAiProviders().where((p) => p.id == id).firstOrNull;
      return provider.id != id || service?.model != provider.model;
    }
    if (old is String) {
      try {
        if (jsonDecode(old)
            case {'providerId': String id, 'model': String model}) {
          return id != provider.id || model != provider.model;
        }
      } on FormatException {
        // An unknown old destination needs explicit consent.
      }
    }
    return true;
  }

  Future<bool> allow() => Prefs().prefs.setBool(_key, true);
}
