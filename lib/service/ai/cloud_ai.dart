import 'dart:convert';

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/cloud_task_preferences.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:crypto/crypto.dart';

/// A provider's URL binds image consent, compression and queued jobs to a
/// destination. A non-HTTP URI cannot be used as an SDK endpoint.
abstract final class CloudAi {
  static Map<String, dynamic>? get selected =>
      CloudServiceProfile.selected('ai');
  static bool get active => selected != null;
  static bool get changed => CloudServiceProfile.changed('ai');
  static bool get connected => CloudServiceProfile.available('ai');
  static String? get scope => CloudServiceProfile.scope('ai');
  static String get defaultId =>
      selected?['activeProviderId']?.toString() ?? '';
  static String _digest(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  static String scopedKey(String key) {
    final scope = CloudServiceProfile.aiPreferenceScope;
    return scope == null ? key : '${CloudTaskPreferences.prefix(scope)}$key';
  }

  static String receiptKey(String key) {
    final scope = CloudServiceProfile.aiReceiptScope;
    return scope == null ? key : '${CloudTaskPreferences.prefix(scope)}$key';
  }

  static AiProtocol? protocol(Object? code) => switch (code) {
        'openai' => AiProtocol.openai,
        'anthropic' => AiProtocol.claude,
        'gemini' => AiProtocol.gemini,
        'responses' => AiProtocol.responses,
        _ => null,
      };
  static String wireProtocol(AiProtocol value) =>
      value == AiProtocol.claude ? 'anthropic' : value.code;

  static String _destination(String scope, String address) => Uri(
          scheme: 'anx-cloud',
          host: Uri.parse(address).host,
          path: '/${_digest(jsonEncode([scope, address]))}')
      .toString();

  static List<AiProvider>? providers() {
    final ai = selected;
    if (ai == null) return null;
    final scope = CloudAi.scope;
    final rows = ai['providers'];
    if (scope == null || rows is! List) return const [];
    final providers = <AiProvider>[];
    for (final row in rows.whereType<Map>()) {
      if (row
          case {
            'id': String id,
            'model': String model,
            'baseUrl': String address
          }) {
        final base = protocol(row['protocol'] ?? 'openai');
        if (id.trim().isEmpty ||
            id == '.' ||
            id == '..' ||
            base == null ||
            !validServiceAddress(address) ||
            model.trim().isEmpty ||
            providers.any((p) => p.id == id)) {
          continue;
        }
        final name = row['name'];
        final overrides = row['modelProtocols'];
        final limits = row['modelContextLimits'];
        final models = <String>{
          model,
          if (row['models'] case List values) ...values.whereType<String>(),
        };
        final protocols = <String, String>{};
        final windows = <String, int>{};
        var valid = true;
        for (final m in models) {
          if (overrides is Map && overrides.containsKey(m)) {
            final code = protocol(overrides[m]);
            if (code == null) {
              valid = false;
              break;
            }
            protocols[m] = code.code;
          }
          final limit =
              (limits is Map ? limits[m] : null) ?? row['contextLimit'];
          if (limit is int && isValidContextLimit(limit)) windows[m] = limit;
        }
        providers.add(AiProvider(
            id: id,
            title: name is String && name.isNotEmpty ? name : id,
            url: _destination(scope, address),
            protocol: base,
            enabled: valid && (row['enabled'] ?? true) == true,
            model: model,
            models: models.toList(),
            modelProtocols: protocols,
            modelContextLimits: windows));
      }
    }
    return providers;
  }

  static bool isVirtual(AiProvider provider) =>
      provider.url.startsWith('anx-cloud://');

  /// Public options belong to the confirmed library, never the device's
  /// provider with the same id. Keep them out of the local provider catalog.
  static ({int? output, double? temperature}) generation(AiProvider provider) {
    final bound = isVirtual(provider) ? scope : null;
    final rows = bound == null ? null : selected?['providers'];
    if (bound != null && rows is List) {
      for (final row in rows.whereType<Map>()) {
        final address = row['baseUrl'];
        if (row['id'] != provider.id ||
            address is! String ||
            !validServiceAddress(address) ||
            _destination(bound, address) != provider.url) {
          continue;
        }
        return (
          output: row['maxTokens'] as int?,
          temperature: (row['temperature'] as num?)?.toDouble(),
        );
      }
    }
    return (output: null, temperature: null);
  }

  static bool available(AiProvider provider) {
    if (!isVirtual(provider)) return !active && provider.hasValidKey;
    if (!provider.enabled || provider.apiKeys.isNotEmpty || !connected) {
      return false;
    }
    return providers()?.any((candidate) =>
            candidate.enabled &&
            candidate.id == provider.id &&
            candidate.url == provider.url &&
            candidate.availableModels.contains(provider.model) &&
            candidate.protocolFor(provider.model) ==
                provider.protocolFor(provider.model)) ==
        true;
  }
}
