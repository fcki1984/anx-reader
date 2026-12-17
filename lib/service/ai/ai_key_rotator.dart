import 'package:anx_reader/models/ai_provider.dart';

/// Helper class for API key rotation logic
class AiKeyRotator {
  // Keep the cursor out of user settings. Completing an old request must
  // never write a stale provider (or a removed key) back to disk.
  static final _cursors = <String, int>{};
  // Only hold key IDs, never the secret. A removed or disabled key must
  // stop being used immediately, including by an open discussion.
  static final _sessions = <(String, String), String>{};

  /// Rotate across sessions. Within one conversation preserve affinity to
  /// the provider account that has seen its prompt prefix.
  static String? getNextKey(AiProvider provider, {String? sessionId}) {
    final enabledKeys = provider.apiKeys
        .where((k) => k.enabled && k.key.trim().isNotEmpty)
        .toList();

    if (enabledKeys.isEmpty) {
      return null;
    }

    final session = sessionId == null || sessionId.isEmpty
        ? null
        : (provider.id, sessionId);
    if (session != null) {
      final previous = _sessions.remove(session);
      for (final item in enabledKeys) {
        if (item.id == previous) {
          _sessions[session] = item.id;
          return item.key;
        }
      }
    }
    final index = _cursors[provider.id] ?? provider.keyIndex;
    _cursors[provider.id] = (index + 1) % enabledKeys.length;
    final selected = enabledKeys[index % enabledKeys.length];
    if (session != null) {
      if (_sessions.length >= 128) _sessions.remove(_sessions.keys.first);
      _sessions[session] = selected.id;
    }
    return selected.key;
  }

  /// Check if the provider has any valid (enabled and non-empty) API keys
  static bool hasValidKey(AiProvider provider) {
    return provider.apiKeys.any((k) => k.enabled && k.key.trim().isNotEmpty);
  }

  /// Get all enabled keys for this provider
  static List<String> getEnabledKeys(AiProvider provider) {
    return provider.apiKeys
        .where((k) => k.enabled && k.key.trim().isNotEmpty)
        .map((k) => k.key)
        .toList();
  }
}
