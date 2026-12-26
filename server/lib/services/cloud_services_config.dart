import '../db/cloud_database.dart';

/// Server-side storage & masking for AI, Translation, and Online TTS service
/// configurations. Raw API keys remain strictly inside SQLite on the server
/// and are never returned to browsers.
class CloudServicesConfigStore {
  CloudServicesConfigStore({required this.db});

  static const String prefGroup = '_cloud_services';

  final CloudDatabase db;

  static Map<String, dynamic> defaultConfig() => {
        'ai': {
          'activeProviderId': 'openai-default',
          'providers': [
            {
              'id': 'openai-default',
              'name': 'OpenAI / 兼容接口',
              'protocol': 'openai',
              'baseUrl': 'https://api.openai.com/v1',
              'apiKey': '',
              'model': 'gpt-4o-mini',
              'temperature': 0.4,
              'maxTokens': 2048,
            },
          ],
        },
        'translate': {
          'provider': 'ai',
          'sourceLang': 'auto',
          'targetLang': 'zh-CN',
          'baseUrl': '',
          'apiKey': '',
          'region': '',
          'defaultMode': 'parallel',
          'stackedMobile': true,
        },
        'tts': {
          'engine': 'browser',
          'baseUrl': 'https://api.openai.com/v1',
          'apiKey': '',
          'model': 'tts-1',
          'voice': 'alloy',
          'speed': 1.0,
        },
      };

  Map<String, dynamic> loadRawConfig() {
    final stored = db.getPreferenceGroup(prefGroup);
    final payload = stored?['payload'];
    if (payload is! Map) return defaultConfig();
    return _deepNormalize(payload.cast<String, dynamic>());
  }

  Map<String, dynamic> loadMaskedConfig() {
    final raw = loadRawConfig();
    final ai = (raw['ai'] as Map).cast<String, dynamic>();
    final providers = (ai['providers'] as List? ?? const []).map((p) {
      final m = Map<String, dynamic>.from(p as Map);
      final key = (m.remove('apiKey') ?? '').toString();
      m['hasApiKey'] = key.isNotEmpty;
      m['apiKeyPreview'] = maskSecret(key);
      return m;
    }).toList();

    final translate = Map<String, dynamic>.from(raw['translate'] as Map);
    final tKey = (translate.remove('apiKey') ?? '').toString();
    translate['hasApiKey'] = tKey.isNotEmpty;
    translate['apiKeyPreview'] = maskSecret(tKey);

    final tts = Map<String, dynamic>.from(raw['tts'] as Map);
    final ttsKey = (tts.remove('apiKey') ?? '').toString();
    tts['hasApiKey'] = ttsKey.isNotEmpty;
    tts['apiKeyPreview'] = maskSecret(ttsKey);

    return {
      'ai': {
        'activeProviderId': ai['activeProviderId'],
        'providers': providers,
      },
      'translate': translate,
      'tts': tts,
    };
  }

  /// Merges incoming config updates while preserving stored API keys unless
  /// explicitly replaced or cleared (`clearApiKey: true`).
  Future<(int seq, Map<String, dynamic> masked)> updateConfig({
    required Map<String, dynamic> incoming,
    required String sourceDevice,
  }) async {
    final existing = loadRawConfig();
    final merged = Map<String, dynamic>.from(existing);

    if (incoming['ai'] is Map) {
      final inAi = (incoming['ai'] as Map).cast<String, dynamic>();
      final exAi = (existing['ai'] as Map).cast<String, dynamic>();
      final exProvidersById = <String, Map<String, dynamic>>{};
      for (final p in (exAi['providers'] as List? ?? const [])) {
        if (p is Map && p['id'] != null) {
          exProvidersById[p['id'].toString()] =
              Map<String, dynamic>.from(p);
        }
      }

      final nextProviders = <Map<String, dynamic>>[];
      if (inAi['providers'] is List) {
        for (final rawP in (inAi['providers'] as List)) {
          if (rawP is! Map) continue;
          final pMap = Map<String, dynamic>.from(rawP);
          final id = (pMap['id'] ?? '').toString().trim();
          if (id.isEmpty) continue;
          final prev = exProvidersById[id];
          final clearKey = pMap.remove('clearApiKey') == true;
          pMap.remove('hasApiKey');
          pMap.remove('apiKeyPreview');
          final submittedKey = (pMap['apiKey'] ?? '').toString().trim();
          if (clearKey) {
            pMap['apiKey'] = '';
          } else if (submittedKey.isNotEmpty && !submittedKey.contains('••')) {
            pMap['apiKey'] = submittedKey;
          } else {
            pMap['apiKey'] = (prev?['apiKey'] ?? '').toString();
          }
          nextProviders.add({
            'id': id,
            'name': (pMap['name'] ?? id).toString().trim(),
            'protocol': _normalizeProtocol(pMap['protocol']?.toString()),
            'baseUrl': (pMap['baseUrl'] ?? '').toString().trim(),
            'apiKey': pMap['apiKey'],
            'model': (pMap['model'] ?? '').toString().trim(),
            'temperature': (pMap['temperature'] as num?)?.toDouble() ?? 0.4,
            'maxTokens': (pMap['maxTokens'] as num?)?.toInt() ?? 2048,
          });
        }
      } else {
        for (final p in (exAi['providers'] as List? ?? const [])) {
          if (p is Map) nextProviders.add(Map<String, dynamic>.from(p));
        }
      }

      final activeId = (inAi['activeProviderId'] ??
              exAi['activeProviderId'] ??
              (nextProviders.isNotEmpty ? nextProviders.first['id'] : ''))
          .toString();
      merged['ai'] = {
        'activeProviderId': activeId,
        'providers': nextProviders,
      };
    }

    if (incoming['translate'] is Map) {
      final inTr = Map<String, dynamic>.from(incoming['translate'] as Map);
      final exTr = Map<String, dynamic>.from(existing['translate'] as Map);
      final clearKey = inTr.remove('clearApiKey') == true;
      inTr.remove('hasApiKey');
      inTr.remove('apiKeyPreview');
      final submittedKey = (inTr['apiKey'] ?? '').toString().trim();
      final nextKey = clearKey
          ? ''
          : (submittedKey.isNotEmpty && !submittedKey.contains('••')
              ? submittedKey
              : (exTr['apiKey'] ?? '').toString());
      merged['translate'] = {
        ...exTr,
        ...inTr,
        'apiKey': nextKey,
      };
    }

    if (incoming['tts'] is Map) {
      final inTts = Map<String, dynamic>.from(incoming['tts'] as Map);
      final exTts = Map<String, dynamic>.from(existing['tts'] as Map);
      final clearKey = inTts.remove('clearApiKey') == true;
      inTts.remove('hasApiKey');
      inTts.remove('apiKeyPreview');
      final submittedKey = (inTts['apiKey'] ?? '').toString().trim();
      final nextKey = clearKey
          ? ''
          : (submittedKey.isNotEmpty && !submittedKey.contains('••')
              ? submittedKey
              : (exTts['apiKey'] ?? '').toString());
      merged['tts'] = {
        ...exTts,
        ...inTts,
        'apiKey': nextKey,
      };
    }

    final seq = await db.writeTxn(() {
      final hlc = db.nextServerHlc(nodeId: sourceDevice);
      return db.upsertPreferenceInTxn(
        prefGroup: prefGroup,
        payload: merged,
        hlc: hlc,
        sourceDevice: sourceDevice,
      );
    });
    return (seq, loadMaskedConfig());
  }

  Map<String, dynamic>? resolveAiProvider({String? providerId}) {
    final raw = loadRawConfig();
    final ai = (raw['ai'] as Map).cast<String, dynamic>();
    final providers = (ai['providers'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (providers.isEmpty) return null;
    final wanted =
        (providerId != null && providerId.isNotEmpty)
            ? providerId
            : (ai['activeProviderId']?.toString() ?? '');
    for (final p in providers) {
      if (p['id']?.toString() == wanted) return p;
    }
    return providers.first;
  }

  static String maskSecret(String secret) {
    final s = secret.trim();
    if (s.isEmpty) return '';
    if (s.length <= 8) return '••••••';
    return '${s.substring(0, 3)}••••${s.substring(s.length - 4)}';
  }

  static String _normalizeProtocol(String? raw) {
    final p = (raw ?? 'openai').toLowerCase().trim();
    if (p == 'anthropic' || p == 'claude') return 'anthropic';
    if (p == 'gemini' || p == 'google') return 'gemini';
    return 'openai';
  }

  static Map<String, dynamic> _deepNormalize(Map<String, dynamic> input) {
    final def = defaultConfig();
    final ai = input['ai'] is Map
        ? Map<String, dynamic>.from(input['ai'] as Map)
        : Map<String, dynamic>.from(def['ai'] as Map);
    final translate = {
      ...(def['translate'] as Map<String, dynamic>),
      if (input['translate'] is Map)
        ...Map<String, dynamic>.from(input['translate'] as Map),
    };
    final tts = {
      ...(def['tts'] as Map<String, dynamic>),
      if (input['tts'] is Map)
        ...Map<String, dynamic>.from(input['tts'] as Map),
    };
    return {
      'ai': ai,
      'translate': translate,
      'tts': tts,
    };
  }
}
