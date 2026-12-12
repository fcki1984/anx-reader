import 'package:anx_reader/models/ai_provider.dart';

/// Helper class for API key rotation logic
class AiKeyRotator {
  // Keep the cursor out of user settings. Completing an old request must
  // never write a stale provider (or a removed key) back to disk.
  static final _cursors = <String, int>{};

  /// Get the next available API key from the provider using round-robin strategy
  /// Returns null if no enabled keys are available
  static String? getNextKey(AiProvider provider) {
    final enabledKeys = getEnabledKeys(provider);

    if (enabledKeys.isEmpty) {
      return null;
    }

    final index = _cursors[provider.id] ?? provider.keyIndex;
    _cursors[provider.id] = (index + 1) % enabledKeys.length;
    return enabledKeys[index % enabledKeys.length];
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
