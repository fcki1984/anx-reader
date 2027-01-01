import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:anx_sync_core/ai_request_queue.dart';
import 'package:anx_sync_core/model_generation.dart';
import 'package:anx_sync_core/pdf_mineru.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import '../db/cloud_database.dart';
import 'search_endpoint.dart';
import 'service_vault.dart';

class ServicesChanged implements Exception {
  const ServicesChanged();
}

/// Server-side storage & masking for AI, Translation, and Online TTS service
/// configurations. The sealed payload and server key are stored separately.
class CloudServicesConfigStore {
  CloudServicesConfigStore({required this.db, required this.vault}) {
    final data = db.getPreferenceGroup(prefGroup)?['payload'];
    if (data is Map && !data.containsKey('sealed')) {
      db.setPrivateServiceConfig(vault.seal(Map<String, dynamic>.from(data)));
    }
  }

  final ServiceVault vault;

  // A shared scene change may redirect AI translation without modifying a key.
  int get revision => db.db.select('''
    SELECT COALESCE(MAX(server_seq),0) AS rev FROM user_preferences
    WHERE pref_group IN ('_cloud_services','group_ai')
  ''').single['rev'] as int;
  bool accepts(String? version) =>
      version == null || version == revision.toString();

  // Scoped to this library. Store only key IDs in the affinity cache.
  final _cursor = <String, int>{};
  final _affinity = <(String, String), String>{};
  late final _queue = AiRequestQueue(
    limit: () => (loadRawConfig()['ai']['rpm'] as int?) ?? 0,
    onWait: (_) {},
  );

  // A chat already has an explicit, immutable model choice. Changing a
  // separate background task cannot redirect it or revoke its tools. When a
  // configuration changed, verify that this model and its actual credential
  // pool are still granted. Probes and legacy SDK calls retain strict checks.
  bool providerCurrent(Map provider) {
    if (provider['_revision'] == revision) return true;
    if (provider['_chatSnapshot'] != true) return false;
    final id = provider['id'], model = provider['model'];
    if (id is! String || model is! String) return false;
    try {
      final choice = jsonEncode([id, model]);
      final task = provider['_chatTask'];
      final live = task is String
          ? forTask(task, expected: choice)
          : modelChoice(choice);
      if (live == null) return false;
      const eq = DeepCollectionEquality();
      return const ['id', 'model', 'baseUrl', 'protocol', 'apiKey',
          'primaryEnabled', 'apiKeys']
          .every((field) => eq.equals(provider[field], live[field]));
    } on FormatException {
      return false;
    }
  }

  void checkProvider(Map provider) {
    if (!providerCurrent(provider)) throw const ServicesChanged();
  }

  /// Resolve one explicitly requested probe. Never merge a browser draft into
  /// the stored configuration or reuse credentials from a different target.
  Map<String, dynamic> providerForTest(String id, Map draft) {
    const invalid = FormatException('Invalid provider test');
    const protocols = {'openai', 'responses', 'anthropic', 'gemini'};
    final model = draft['model'],
        protocol = draft['protocol'],
        effective = draft['modelProtocol'];
    final address = _validateUrl(draft['baseUrl']);
    if (id.isEmpty ||
        address.isEmpty ||
        model is! String ||
        model.isEmpty ||
        model.trim() != model ||
        model.length > 512 ||
        model.contains(RegExp(r'[\r\n]')) ||
        !protocols.contains(protocol) ||
        !protocols.contains(effective)) throw invalid;
    final slot = draft['savedSlot'];
    String key;
    if (slot != null) {
      if (slot is! String || draft['key'] != null) throw invalid;
      final saved = resolveAiProvider(providerId: id);
      if (saved == null ||
          saved['baseUrl'] != address ||
          saved['_defaultProtocol'] != protocol ||
          forModel(saved, model)['protocol'] != effective) throw invalid;
      if (slot == 'primary') {
        if (saved['primaryEnabled'] == false) throw invalid;
        key = saved['apiKey'] as String? ?? '';
        if (key.isEmpty && (saved['apiKeys'] as List? ?? const []).isNotEmpty)
          throw invalid;
      } else {
        final item = (saved['apiKeys'] as List? ?? const [])
            .whereType<Map>()
            .where((k) => k['id'] == slot && k['enabled'] != false)
            .firstOrNull;
        key = item?['key'] as String? ?? '';
        if (key.isEmpty) throw invalid;
      }
    } else {
      key = (draft['key'] as String? ?? '').trim();
      if (key.isEmpty || key.contains('••') || key.contains(RegExp(r'[\r\n]')))
        throw invalid;
    }
    return {
      'id': id,
      '_draftTest': true,
      '_revision': revision,
      'model': model,
      'protocol': effective,
      'baseUrl': address,
      'apiKey': key,
    };
  }

  /// Reserve once per generation, not for each step of the same tool loop.
  Future<String> acquire(Map provider,
      {String? affinity, Future<void>? abort, bool Function()? allowed}) async {
    var cancelled = false;
    abort?.then((_) => cancelled = true,
        onError: (Object _) => cancelled = true);
    bool current() =>
        !cancelled && providerCurrent(provider) && (allowed?.call() ?? true);
    if (!current() || !await _queue.enter(current) || !current())
      throw const ServicesChanged();
    final slots = provider['apiKeys'] as List? ?? const [];
    final keys = <String, String>{
      if ((provider['apiKey'] as String?)?.isNotEmpty == true &&
          provider['primaryEnabled'] != false)
        'primary': provider['apiKey'],
      for (final m in slots)
        if (m['enabled'] != false && (m['key'] as String).isNotEmpty)
          m['id']: m['key'],
    };
    if (keys.isEmpty) {
      if (slots.isNotEmpty || provider['primaryEnabled'] == false)
        throw const ServicesChanged();
      return ''; // Explicitly keyless, e.g. a local inference server.
    }
    if (provider['_draftTest'] == true) return keys.values.single;
    final id = provider['id'] as String;
    final session = (affinity ?? '').isEmpty ? null : (id, affinity!);
    if (session != null) {
      final last = _affinity.remove(session);
      if (last != null && keys.containsKey(last)) {
        _affinity[session] = last;
        return keys[last]!;
      }
    }
    final i = (_cursor[id] ?? 0) % keys.length;
    final slot = keys.keys.elementAt(i);
    _cursor[id] = (i + 1) % keys.length;
    if (session != null) {
      if (_affinity.length >= 128) _affinity.remove(_affinity.keys.first);
      _affinity[session] = slot;
    }
    return keys[slot]!;
  }

  static String _validateUrl(Object? raw, {bool query = false}) {
    final value = (raw as String? ?? '').trim();
    if (value.isEmpty) return value;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !{'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535 ||
        RegExp(r'[\s\\]').hasMatch(value) ||
        (uri.hasQuery &&
            (!query ||
                uri.queryParameters.keys.any((k) => RegExp(
                        r'key|auth|token|secret|pass|sign|credential',
                        caseSensitive: false)
                    .hasMatch(k))))) {
      throw const FormatException('Invalid service address');
    }
    return value;
  }

  static List<Map<String, dynamic>> _mergeKeys(
      Map input, Map? previous, bool sameTarget) {
    final old = (previous?['apiKeys'] as List? ?? const []).whereType<Map>();
    final items = input['apiKeys'];
    if (items == null)
      return sameTarget
          ? [for (final p in old) Map<String, dynamic>.from(p)]
          : [];
    if (items is! List || items.length > 128)
      throw const FormatException('Invalid keys');
    final byId = {for (final p in old) p['id']: p};
    final seen = <String>{'primary'};
    return items.map((item) {
      if (item is! Map) throw const FormatException('Invalid key');
      final id = (item['id'] as String? ?? '').trim();
      if (id.isEmpty || id.length > 128 || !seen.add(id))
        throw const FormatException('Duplicate key ID');
      final value = (item['key'] as String? ?? '').trim();
      if (value.contains(RegExp(r'[\r\n]')))
        throw const FormatException('Invalid key');
      final key = item['clearApiKey'] == true
          ? ''
          : value.isNotEmpty && !value.contains('••')
              ? value
              : sameTarget
                  ? (byId[id]?['key'] ?? '')
                  : '';
      return <String, dynamic>{
        'id': id,
        'label': (item['label'] as String? ?? '').trim(),
        'enabled': item['enabled'] != false,
        'key': key
      };
    }).toList();
  }

  static Map<String, dynamic> _overrides(dynamic raw, List<String> models,
      {bool limit = false}) {
    if (raw == null) return {};
    if (raw is! Map) throw const FormatException('Invalid overrides');
    final out = <String, dynamic>{};
    for (final e in raw.entries) {
      if (!models.contains(e.key)) continue;
      final v = e.value;
      if (limit
          ? (v is! int || v < 1 || v > 9007199254740991)
          : !const ['openai', 'responses', 'anthropic', 'gemini'].contains(v)) {
        throw const FormatException('Invalid model override');
      }
      out[e.key] = v;
    }
    return out;
  }

  static String translationUrl(Map config) {
    final base = (config['baseUrl'] ?? '').toString().trim();
    if (base.isNotEmpty) return base;
    return switch (config['provider']) {
      'deepl' => (config['apiKey'] ?? '').toString().endsWith(':fx')
          ? 'https://api-free.deepl.com/v2/translate'
          : 'https://api.deepl.com/v2/translate',
      'microsoft' => 'https://api.cognitive.microsofttranslator.com/translate',
      'google' => 'https://translation.googleapis.com/language/translate/v2',
      _ => ''
    };
  }

  static const translationProviders = {
    'ai',
    'deepl',
    'google',
    'microsoft',
    'custom'
  };

  static const scenes = ['chat', 'inline', 'translate', 'ocr', 'title'];
  static const optionalTasks = {
    'bookAgent',
    'webAgent',
    'followUp',
    'memory',
    'compression'
  };
  static const efforts = ['', 'auto', 'low', 'medium', 'high'];

  static List<String> _modelList(dynamic models, dynamic primary) {
    if (models is! List || models.any((m) => m is! String)) {
      throw const FormatException('Invalid model list');
    }
    return {
      if (primary is String && primary.trim().isNotEmpty) primary.trim(),
      for (final m in models.cast<String>())
        if (m.trim().isNotEmpty) m.trim(),
    }.toList();
  }

  static const String prefGroup = '_cloud_services';

  final CloudDatabase db;

  static Map<String, dynamic> defaultConfig() => {
        'rapidOcr': {'threads': 1},
        'ai': {
          'activeProviderId': '',
          'providers': <Map<String, dynamic>>[],
        },
        'search': {'baseUrl': '', 'apiKey': ''},
        'mineru': {'baseUrl': 'https://mineru.net', 'apiKey': ''},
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

  /// Server-local RapidOCR CPU parallelism. This is a cloud-library setting,
  /// read for each page so a change applies to the next page without restarting
  /// a worker or touching remote OCR engines.
  int get rapidOcrThreads {
    try {
      final value = (loadRawConfig()['rapidOcr'] as Map?)?['threads'];
      return value is int && const {1, 2, 4}.contains(value) ? value : 1;
    } on ServiceKeyUnavailable {
      return 1;
    }
  }

  Map<String, dynamic> loadRawConfig() {
    final stored = db.getPreferenceGroup(prefGroup);
    final payload = stored?['payload'];
    if (payload is! Map) return defaultConfig();
    return _deepNormalize(vault.open(payload.cast<String, dynamic>()));
  }

  Future<bool> resetLockedConfig(String source) => db.writeTxn(() {
        try {
          loadRawConfig();
          return false; // Another tab or the operator has already recovered it.
        } on ServiceKeyUnavailable {
          final original = db.getPreferenceGroup(prefGroup)!;
          final next = vault.seal(defaultConfig());
          // Keep the inaccessible ciphertext for the operator, outside public APIs.
          db.upsertPreferenceInTxn(
              prefGroup: '_locked_services_${original['serverSeq']}',
              payload: Map<String, dynamic>.from(original['payload'] as Map),
              hlc: db.nextServerHlc(nodeId: source),
              sourceDevice: source);
          db.upsertPreferenceInTxn(
              prefGroup: prefGroup,
              payload: next,
              hlc: db.nextServerHlc(nodeId: source),
              sourceDevice: source);
          return true;
        }
      });

  // A chat can recognize a moved provider without copying its URL or keys
  // into history. Pair this tag with the resolved model protocol.
  static String endpointTag(Map provider) => sha256
      .convert(utf8.encode(jsonEncode([provider['id'], provider['baseUrl']])))
      .toString();

  Map<String, dynamic> loadMaskedConfig() {
    final raw = loadRawConfig();
    final ai = (raw['ai'] as Map).cast<String, dynamic>();
    final providers = (ai['providers'] as List? ?? const []).map((p) {
      final m = Map<String, dynamic>.from(p as Map);
      // Availability must include the primary key even when secondary
      // slots are present but disabled. Only then redact the secret.
      m['available'] = _available(m);
      m['endpointTag'] = endpointTag(m);
      final history = ai['legacyEndpoints']?[m['id']];
      if (history is Map) m['legacyEndpoints'] = history;
      final key = (m.remove('apiKey') ?? '').toString();
      m['apiKeys'] = [
        for (final slot in (m['apiKeys'] as List? ?? const []))
          {
            'id': slot['id'],
            'enabled': slot['enabled'],
            'label': slot['label'],
            'hasApiKey': (slot['key'] as String).isNotEmpty,
          }
      ];
      m['hasApiKey'] = key.isNotEmpty;
      m['apiKeyPreview'] = maskSecret(key);
      return m;
    }).toList();

    Map<String, dynamic> maskedTranslation(Map saved) {
      final translate = Map<String, dynamic>.from(saved);
      final aiTranslation = translate['provider'] == 'ai';
      final translator = aiTranslation ? forScene('translate') : null;
      translate['effectiveBaseUrl'] = aiTranslation
          ? (translator?['baseUrl'] ?? '')
          : translationUrl(translate);
      translate['effectiveProviderId'] = translator?['id'] ?? '';
      translate['effectiveProtocol'] = translator?['protocol'] ?? '';
      translate['effectiveModel'] = translator?['model'] ?? '';
      final key = (translate.remove('apiKey') ?? '').toString();
      translate['hasApiKey'] = key.isNotEmpty;
      translate['apiKeyPreview'] = maskSecret(key);
      return translate;
    }

    final search = raw['search'] as Map;
    final mineru = raw['mineru'] as Map;
    final tts = Map<String, dynamic>.from(raw['tts'] as Map);
    final ttsKey = (tts.remove('apiKey') ?? '').toString();
    tts['hasApiKey'] = ttsKey.isNotEmpty;
    tts['apiKeyPreview'] = maskSecret(ttsKey);

    return {
      'revision': revision,
      'rapidOcr': {
        'threads': switch ((raw['rapidOcr'] as Map?)?['threads']) {
          1 || 2 || 4 => (raw['rapidOcr'] as Map)['threads'] as int,
          _ => 1,
        }
      },
      'ai': {
        'rpm': ai['rpm'] ?? 0,
        if (ai['optionalModels'] case Map choices when choices.isNotEmpty)
          'optionalModels': choices,
        if (ai['taskDefaults'] case Map choices when choices.isNotEmpty)
          'taskDefaults': choices,
        'scenes': {for (final scene in scenes) scene: _sceneDisplay(scene)},
        'routes': {
          for (final scene in scenes)
            if (_choice(scene) case final Map choice)
              scene: {'id': choice['providerId'], 'model': choice['model']}
        },
        'efforts': {
          for (final scene in scenes)
            if (_effort(scene) case final String effort) scene: effort,
        },
        'activeProviderId': ai['activeProviderId'],
        'providers': providers,
      },
      'mineru': {
        'baseUrl': mineru['baseUrl'],
        'hasApiKey': (mineru['apiKey'] ?? '').toString().isNotEmpty
      },
      'search': {
        'baseUrl': search['baseUrl'],
        'hasApiKey': (search['apiKey'] ?? '').toString().isNotEmpty
      },
      'translate': maskedTranslation(raw['translate']),
      'selectionTranslate': raw['selectionTranslate'] == null
          ? null
          : maskedTranslation(raw['selectionTranslate']),
      'tts': tts,
    };
  }

  /// Merges incoming config updates while preserving stored API keys unless
  /// explicitly replaced or cleared (`clearApiKey: true`).
  Future<(int seq, Map<String, dynamic> masked)> updateConfig({
    required Map<String, dynamic> incoming,
    required String sourceDevice,
  }) async {
    final before = revision;
    if (incoming.containsKey('revision') && incoming['revision'] != before)
      throw const ServicesChanged();
    final existing = loadRawConfig();
    final merged = Map<String, dynamic>.from(existing);

    final changes = <String, String>{};
    if (incoming.containsKey('rapidOcr')) {
      final settings = incoming['rapidOcr'];
      if (settings is! Map ||
          settings.keys.any((key) => key != 'threads') ||
          settings['threads'] is! int ||
          !const {1, 2, 4}.contains(settings['threads'])) {
        throw const FormatException('Invalid RapidOCR thread count');
      }
      merged['rapidOcr'] = {'threads': settings['threads']};
    } else {
      final stored = existing['rapidOcr'];
      merged['rapidOcr'] = {
        'threads': stored is Map && const {1, 2, 4}.contains(stored['threads'])
            ? stored['threads']
            : 1
      };
    }
    if (incoming['ai'] is Map) {
      final inAi = (incoming['ai'] as Map).cast<String, dynamic>();
      final exAi = (existing['ai'] as Map).cast<String, dynamic>();
      final exProvidersById = <String, Map<String, dynamic>>{};
      for (final p in (exAi['providers'] as List? ?? const [])) {
        if (p is Map && p['id'] != null) {
          exProvidersById[p['id'].toString()] = Map<String, dynamic>.from(p);
        }
      }

      final nextProviders = <Map<String, dynamic>>[];
      if (inAi['providers'] is List) {
        for (final rawP in (inAi['providers'] as List)) {
          if (rawP is! Map) continue;
          final pMap = Map<String, dynamic>.from(rawP);
          final id = (pMap['id'] ?? '').toString().trim();
          if (id.isEmpty) continue;
          if (nextProviders.any((p) => p['id'] == id)) {
            throw const FormatException('Duplicate provider');
          }
          final prev = exProvidersById[id];
          final url = _validateUrl(pMap['baseUrl']);
          final protocol = _normalizeProtocol(pMap['protocol']?.toString());
          final sameTarget =
              prev?['baseUrl'] == url && prev?['protocol'] == protocol;
          final model = (pMap['model'] as String? ?? '').trim();
          final models =
              _modelList(pMap['models'] ?? prev?['models'] ?? [], model);
          final clearKey = pMap.remove('clearApiKey') == true;
          pMap.remove('hasApiKey');
          pMap.remove('apiKeyPreview');
          final submittedKey = (pMap['apiKey'] ?? '').toString().trim();
          if (clearKey) {
            pMap['apiKey'] = '';
          } else if (submittedKey.isNotEmpty && !submittedKey.contains('••')) {
            pMap['apiKey'] = submittedKey;
          } else {
            pMap['apiKey'] = sameTarget ? (prev?['apiKey'] ?? '') : '';
          }
          final output = pMap.containsKey('maxTokens')
              ? pMap['maxTokens']
              : prev?['maxTokens'];
          if (output != null &&
              (output is! int || output < 1 || output > 9007199254740991)) {
            throw const FormatException('Invalid output limit');
          }
          final prefix = pMap['prefix'] ?? prev?['prefix'] ?? '';
          if (prefix is! String ||
              prefix.length > 128 ||
              RegExp(r'[\x00-\x1f\x7f]').hasMatch(prefix)) {
            throw const FormatException('Invalid model prefix');
          }
          nextProviders.add({
            'id': id,
            if (prefix.trim().isNotEmpty) 'prefix': prefix.trim(),
            'name': (pMap['name'] ?? id).toString().trim(),
            'enabled': (pMap['enabled'] ?? prev?['enabled']) != false,
            'protocol': protocol,
            'baseUrl': url,
            'primaryEnabled':
                (pMap['primaryEnabled'] ?? prev?['primaryEnabled']) != false,
            'apiKey': pMap['apiKey'],
            'apiKeys': _mergeKeys(pMap, prev, sameTarget),
            'model': model,
            if (pMap['models'] != null || prev?['models'] != null)
              'models': models,
            'modelProtocols': _overrides(
                pMap['modelProtocols'] ?? prev?['modelProtocols'], models),
            'modelContextLimits': _overrides(
                pMap['modelContextLimits'] ?? prev?['modelContextLimits'],
                models,
                limit: true),
            'temperature': switch (
                pMap['temperature'] ?? prev?['temperature']) {
              num value when value.isFinite && value >= 0 && value <= 2 =>
                value.toDouble(),
              null => 0.8,
              _ => throw const FormatException('Invalid temperature')
            },
            'contextLimit': switch (
                pMap['contextLimit'] ?? prev?['contextLimit']) {
              int value when value >= 1 && value <= 9007199254740991 => value,
              null => 256000,
              _ => throw const FormatException('Invalid context limit')
            },
            if (output != null) 'maxTokens': output,
            if (output == 2048) 'maxTokensExplicit': true,
          });
        }
      } else {
        for (final p in (exAi['providers'] as List? ?? const [])) {
          if (p is Map) nextProviders.add(Map<String, dynamic>.from(p));
        }
      }

      final activeId =
          (inAi['activeProviderId'] ?? exAi['activeProviderId'] ?? '')
              .toString();
      final routes = inAi['routes'] ?? const {};
      final levels = inAi['efforts'] ?? const {};
      if (routes is! Map ||
          levels is! Map ||
          [...routes.keys, ...levels.keys].any((k) => !scenes.contains(k))) {
        throw const FormatException('Unknown scene');
      }
      // The Web editor no longer selects one provider for every task.
      // Freeze inherited routes before a gateway's primary model is edited
      // or deleted. Existing explicit routes (including broken ones) win.
      if (inAi['providers'] is List && !inAi.containsKey('activeProviderId')) {
        final initial = exProvidersById.isEmpty && activeId.isEmpty
            ? nextProviders.firstOrNull
            : exProvidersById[activeId];
        final inherited = nextProviders.where((p) => p['id'] == activeId).firstOrNull;
        if (initial != null &&
            (initial['model'] ?? '').toString().isNotEmpty &&
            initial['model'] != inherited?['model']) {
          for (final scene in scenes) {
            if (routes.containsKey(scene)) continue;
            try {
              if (_choice(scene, strict: true) != null) continue;
            } on FormatException {
              continue; // Only an explicit user choice resolves a conflict.
            }
            changes['aiRoute_$scene'] = jsonEncode({
              'providerId': initial['id'],
              'model': initial['model'],
            });
          }
        }
      }
      for (final item in routes.entries) {
        final value = item.value;
        final name = 'aiRoute_${item.key}';
        if (value == null) {
          changes[name] = '';
          continue;
        }
        if (value is! Map ||
            value['id'] is! String ||
            value['model'] is! String ||
            !nextProviders.any((p) =>
                p['id'] == value['id'] &&
                (p['model'] == value['model'] ||
                    (p['models'] as List?)?.contains(value['model']) ==
                        true)) ||
            (value['model'] as String).trim().isEmpty) {
          throw const FormatException('Invalid scene selection');
        }
        changes[name] =
            jsonEncode({'providerId': value['id'], 'model': value['model']});
      }
      for (final level in levels.entries) {
        if (!efforts.contains(level.value))
          throw const FormatException('Unknown effort');
        changes['aiEffort_${level.key}'] = level.value;
      }
      final rpm = inAi['rpm'] ?? exAi['rpm'] ?? 0;
      if (rpm is! int || rpm < 0 || rpm > 100000)
        throw const FormatException('Invalid RPM');
      // Old clients may still edit optionalModels. Never promote one of
      // those hints to an effective route, even on a full catalog update.
      Map<String, dynamic> choices(String key) {
        final items = inAi.containsKey(key) ? inAi[key] : exAi[key] ?? const {};
        if (items is! Map ||
            items.keys.any((name) => !optionalTasks.contains(name))) {
          throw const FormatException('Unknown optional task');
        }
        final result = <String, dynamic>{};
        for (final name in optionalTasks) {
          final item = items[name];
          if (item == null) {
            // Remember an explicit stop. An older pinned device model must
            // not quietly become effective again after a default is removed.
            if (key == 'taskDefaults' &&
                (items.containsKey(name) ||
                    exAi[key] is Map && exAi[key].containsKey(name))) {
              result[name] = null;
            }
            continue;
          }
          if (item is! Map ||
              item['id'] is! String ||
              item['model'] is! String ||
              item.keys.any((field) =>
                  !const {'id', 'model', 'effort'}.contains(field)) ||
              !efforts.contains(item['effort'] ?? '')) {
            throw const FormatException('Invalid optional task model');
          }
          final model = item['model'] as String;
          final provider = nextProviders
              .where((p) =>
                  p['id'] == item['id'] &&
                  (p['model'] == model ||
                      (p['models'] as List?)?.contains(model) == true))
              .firstOrNull;
          if (model.trim().isEmpty || provider == null) {
            if (!inAi.containsKey(key)) {
              if (key == 'taskDefaults') result[name] = null;
              continue;
            }
            throw const FormatException('Unknown optional task model');
          }
          final effortAllowed = key == 'taskDefaults'
              ? supportsModelEffort(
                  forModel(provider, model)['protocol'], model)
              : name != 'bookAgent' && name != 'webAgent';
          result[name] = {
            'id': item['id'],
            'model': model,
            if (effortAllowed &&
                const {'low', 'medium', 'high'}.contains(item['effort']))
              'effort': item['effort'],
          };
        }
        return result;
      }

      // Pre-snapshot conversations may have only a provider/model pair.
      // Remember the first known destination before it moves or disappears.
      // Older clients cannot overwrite these server-owned endpoint tags.
      final history = Map<String, dynamic>.from(exAi['legacyEndpoints'] ?? {});
      for (final entry in exProvidersById.entries) {
        final previous = entry.value;
        final next = nextProviders.where((p) => p['id'] == entry.key).firstOrNull;
        final beforeTag = endpointTag(previous);
        final nextTag = next == null ? null : endpointTag(next);
        final remaining = _modelList(next?['models'] ?? [], next?['model']).toSet();
        for (final model in _modelList(previous['models'] ?? [], previous['model'])) {
          final protocol = forModel(previous, model)['protocol'];
          if (next != null &&
              remaining.contains(model) &&
              beforeTag == nextTag &&
              protocol == forModel(next, model)['protocol']) continue;
          final tags = history[entry.key] ??= <String, dynamic>{};
          tags[model] ??= '$beforeTag:$protocol';
        }
      }
      final optional = choices('optionalModels');
      final defaults = choices('taskDefaults');
      merged['ai'] = {
        'rpm': rpm,
        'activeProviderId': activeId,
        if (history.isNotEmpty) 'legacyEndpoints': history,
        if (optional.isNotEmpty) 'optionalModels': optional,
        if (defaults.isNotEmpty) 'taskDefaults': defaults,
        'providers': nextProviders,
      };
    }

    for (final service in ['search', 'mineru']) {
      final patch = incoming[service];
      if (patch is! Map) continue;
      final old = existing[service] as Map;
      final url = (patch['baseUrl'] ?? old['baseUrl']).toString().trim();
      final key = (patch['apiKey'] ?? '').toString().trim();
      final sameTarget = service == 'search'
          ? sameSearchTarget(old['baseUrl'] as String? ?? '', url)
          : url == old['baseUrl'];
      if (service == 'mineru' && url.isNotEmpty) {
        if (!MineruClient.validConfig(
            url: url, token: key, requireToken: false)) {
          throw const FormatException('Invalid OCR endpoint');
        }
      }
      merged[service] = {
        'baseUrl': url,
        'apiKey': patch['clearApiKey'] == true
            ? ''
            : key.isNotEmpty
                ? key
                : sameTarget
                    ? old['apiKey']
                    : ''
      };
    }
    // Omission preserves a saved selection service when an older client saves
    // the full-text service. Only an explicit null restores inheritance.
    for (final slot in ['translate', 'selectionTranslate']) {
      if (!incoming.containsKey(slot)) continue;
      if (slot == 'selectionTranslate' && incoming[slot] == null) {
        merged.remove(slot);
        continue;
      }
      if (incoming[slot] is! Map) {
        throw const FormatException('Invalid translation service');
      }
      final inTr = Map<String, dynamic>.from(incoming[slot] as Map);
      if (existing[slot] == null && !inTr.containsKey('provider')) {
        throw const FormatException('Missing selection service');
      }
      // An independent service must never inherit the other slot's secret.
      final exTr = Map<String, dynamic>.from(
          (existing[slot] ?? defaultConfig()['translate']) as Map);
      if (inTr.containsKey('provider') &&
          !translationProviders.contains(inTr['provider'])) {
        throw const FormatException('Unknown translation service');
      }
      if (inTr.containsKey('provider') &&
          inTr['provider'] != exTr['provider']) {
        // A provider-only patch cannot reuse the previous provider's gateway.
        inTr['baseUrl'] ??= '';
        inTr['region'] ??= '';
      }
      final clearKey = inTr.remove('clearApiKey') == true;
      inTr.removeWhere((k, v) => !{
            'provider',
            'sourceLang',
            'targetLang',
            'baseUrl',
            'region',
            'defaultMode',
            'stackedMobile',
            'apiKey'
          }.contains(k));
      if (inTr.containsKey('baseUrl'))
        inTr['baseUrl'] = _validateUrl(inTr['baseUrl'], query: true);
      final submittedKey = (inTr['apiKey'] ?? '').toString().trim();
      final nextKey = clearKey
          ? ''
          : (submittedKey.isNotEmpty && !submittedKey.contains('••')
              ? submittedKey
              : _sameTarget(exTr, inTr, 'provider')
                  ? (exTr['apiKey'] ?? '').toString()
                  : '');
      merged[slot] = {
        ...exTr,
        ...inTr,
        'apiKey': nextKey,
      };
    }

    if (incoming['tts'] is Map) {
      final inTts = Map<String, dynamic>.from(incoming['tts'] as Map);
      final exTts = Map<String, dynamic>.from(existing['tts'] as Map);
      final clearKey = inTts.remove('clearApiKey') == true;
      inTts.removeWhere((k, v) => !{
            'engine',
            'instructions',
            'model',
            'voice',
            'speed',
            'baseUrl',
            'apiKey'
          }.contains(k));
      if (inTts.containsKey('baseUrl'))
        inTts['baseUrl'] = _validateUrl(inTts['baseUrl'], query: true);
      inTts.remove('apiKeyPreview');
      final submittedKey = (inTts['apiKey'] ?? '').toString().trim();
      final nextKey = clearKey
          ? ''
          : (submittedKey.isNotEmpty && !submittedKey.contains('••')
              ? submittedKey
              : _sameTarget(exTts, inTts, 'engine')
                  ? (exTts['apiKey'] ?? '').toString()
                  : '');
      merged['tts'] = {
        ...exTts,
        ...inTts,
        'apiKey': nextKey,
      };
    }

    final seq = await db.writeTxn(() {
      if (revision != before) throw const ServicesChanged();
      if (changes.isNotEmpty) {
        final current =
            db.getPreferenceGroup('group_ai')?['payload'] as Map? ?? {};
        final entries =
            Map<String, dynamic>.from(current['entries'] as Map? ?? {});
        final stamp = db.nextServerHlc(nodeId: sourceDevice);
        for (final change in changes.entries) {
          final old = entries[change.key];
          final value = jsonEncode(change.value);
          // A user picking an explicit destination resolves only this field.
          entries[change.key] = (old is Map
                  ? ThoughtVersions.fromJson(old).write(stamp, value)
                  : ThoughtVersions.initial(stamp, value))
              .toJson();
        }
        db.upsertPreferenceInTxn(
            prefGroup: 'group_ai',
            payload: {
              ...current,
              'version': 1,
              'device': sourceDevice,
              'entries': entries
            },
            hlc: stamp,
            sourceDevice: sourceDevice);
      }
      final hlc = db.nextServerHlc(nodeId: sourceDevice);
      return db.upsertPreferenceInTxn(
        prefGroup: prefGroup,
        payload: vault.seal(merged),
        hlc: hlc,
        sourceDevice: sourceDevice,
      );
    });
    return (seq, loadMaskedConfig());
  }

  String? readAiPreference(String key, {bool strict = false}) {
    final group = db.getPreferenceGroup('group_ai')?['payload'];
    final entries = group is Map ? group['entries'] : null;
    if (entries is Map && entries.containsKey(key)) {
      final versions = ThoughtVersions.fromJson(entries[key] as Map);
      if (versions.pending) {
        if (strict) throw const FormatException('Conflicting scene selection');
        return null;
      }
      if (versions.deleted || versions.visible == null) return null;
      final value = jsonDecode(versions.visible!);
      if (value is String) return value;
      if (strict) throw const FormatException('Invalid scene selection');
      return null;
    }
    final legacy = db.getPreferenceGroup('legacy_settings')?['payload'];
    final item = legacy is Map && legacy['entries'] is Map
        ? legacy['entries'][key]
        : null;
    final entry = item is Map ? item['entry'] : null;
    return entry is Map && entry['value'] is String ? entry['value'] : null;
  }

  Map<String, String>? _choice(String scene, {bool strict = false}) {
    try {
      final route = readAiPreference('aiRoute_$scene', strict: strict);
      if (route == null || route.isEmpty) return null;
      final item = jsonDecode(route);
      if (item case {'providerId': String id, 'model': String model}
          when id.trim().isNotEmpty && model.trim().isNotEmpty) {
        return {'providerId': id, 'model': model};
      }
      throw const FormatException('Invalid scene selection');
    } on FormatException {
      if (strict) rethrow;
      return null;
    } on TypeError {
      if (strict) rethrow;
      return null;
    }
  }

  String? _effort(String scene) {
    final level = readAiPreference('aiEffort_$scene');
    return level == 'auto' || level == '' || !efforts.contains(level)
        ? null
        : level;
  }

  // Never send material to a default service if a specific selection is missing.
  Map<String, dynamic>? forScene(String scene, {String? providerId}) {
    try {
      // A conversation can override the destination, never the scene's effort.
      final choice = providerId == null ? _choice(scene, strict: true) : null;
      final provider =
          resolveAiProvider(providerId: providerId ?? choice?['providerId']);
      if (provider == null) return null;
      final model = choice?['model'] ?? provider['model'];
      // Pre-catalogue configurations may use arbitrary compatible gateway aliases.
      if (model is! String ||
          model.trim().isEmpty ||
          provider['models'] is List &&
              !(provider['models'] as List).contains(model)) return null;
      return {
        ...forModel(provider, model),
        if (_effort(scene) case final String effort) 'effort': effort
      };
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// The calling route must have independently verified the reader's grant.
  /// A removed or disabled task never resolves to the main conversation.
  Map<String, dynamic>? forTask(String task, {String? expected}) {
    if (!optionalTasks.contains(task)) return null;
    final choices = loadRawConfig()['ai']['taskDefaults'];
    if (choices is! Map || choices[task] is! Map) return null;
    final choice = choices[task] as Map;
    final id = jsonEncode([choice['id'], choice['model']]);
    if (expected != null && id != expected) return null;
    final provider = modelChoice(id);
    if (provider == null || (provider['baseUrl'] ?? '').toString().isEmpty) {
      return null;
    }
    return {
      ...provider,
      'effort': supportsModelEffort(provider['protocol'], provider['model'])
          ? choice['effort'] ?? 'auto'
          : 'auto',
    };
  }

  Map<String, dynamic>? modelChoice(String encoded) {
    final pair = jsonDecode(encoded);
    if (pair is! List ||
        pair.length != 2 ||
        pair[0] is! String ||
        pair[1] is! String ||
        (pair[0] as String).isEmpty) return null;
    final provider = resolveAiProvider(providerId: pair[0]);
    if (provider == null ||
        (provider['model'] != pair[1] &&
            (provider['models'] as List?)?.contains(pair[1]) != true))
      return null;
    return forModel(provider, pair[1]);
  }

  static Map<String, dynamic> forModel(
          Map<String, dynamic> provider, String model) =>
      {
        ...provider,
        'model': model,
        'protocol': provider['modelProtocols']?[model] ??
            provider['_defaultProtocol'] ??
            provider['protocol'],
        'contextLimit': provider['modelContextLimits']?[model] ??
            provider['_defaultLimit'] ??
            provider['contextLimit'] ??
            256000,
      };

  Map<String, String>? _sceneDisplay(String scene) {
    final provider = forScene(scene);
    if (provider == null) return null;
    return {
      'id': provider['id']?.toString() ?? '',
      'model': provider['model']?.toString() ?? ''
    };
  }

  Map<String, dynamic>? resolveAiProvider({String? providerId}) {
    final raw = loadRawConfig();
    final ai = (raw['ai'] as Map).cast<String, dynamic>();
    final providers = (ai['providers'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (providers.isEmpty) return null;
    final wanted = (providerId != null && providerId.isNotEmpty)
        ? providerId
        : (ai['activeProviderId']?.toString() ?? '');
    for (final p in providers) {
      if (p['id']?.toString() != wanted || p['enabled'] == false) continue;
      if (!_available(p)) return null;
      return forModel({
        ...p,
        '_revision': revision,
        '_defaultProtocol': p['protocol'] ?? 'openai',
        '_defaultLimit': p['contextLimit'] ?? 256000
      }, p['model'] ?? '');
    }
    return null;
  }

  static bool _available(Map p) {
    final keys = p['apiKeys'] as List? ?? const [];
    return p['enabled'] != false &&
        (p['primaryEnabled'] != false &&
                (keys.isEmpty || (p['apiKey'] ?? '').toString().isNotEmpty) ||
            keys.any((k) =>
                k['enabled'] != false &&
                (k['key'] ?? '').toString().isNotEmpty));
  }

  static bool _sameTarget(Map current, Map patch, String type) => [
        'baseUrl',
        type,
        'region'
      ].every((k) => !patch.containsKey(k) || current[k] == patch[k]);

  static String maskSecret(String secret) {
    final s = secret.trim();
    if (s.isEmpty) return '';
    return '••••••';
  }

  static String _normalizeProtocol(String? raw) {
    final p = (raw ?? 'openai').toLowerCase().trim();
    if (p == 'responses') return p;
    if (p == 'anthropic' || p == 'claude') return 'anthropic';
    if (p == 'gemini' || p == 'google') return 'gemini';
    return 'openai';
  }

  static Map<String, dynamic> _deepNormalize(Map<String, dynamic> input) {
    final def = defaultConfig();
    final ai = input['ai'] is Map
        ? Map<String, dynamic>.from(input['ai'] as Map)
        : Map<String, dynamic>.from(def['ai'] as Map);
    // Older builds stored 2048 even though the UI offered no output control.
    // Interpret only that unmarked legacy value as automatic. A newly chosen
    // 2048, or any other explicit value, must survive restarts and edits.
    if (ai['providers'] case final List providers) {
      ai['providers'] = [
        for (final p in providers)
          if (p is Map &&
              p['maxTokens'] == 2048 &&
              p['maxTokensExplicit'] != true)
            Map<String, dynamic>.from(p)..remove('maxTokens')
          else
            p,
      ];
    }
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
    final rapid = input['rapidOcr'];
    final threads = rapid is Map ? rapid['threads'] : null;
    return {
      'rapidOcr': {
        'threads':
            threads is int && const {1, 2, 4}.contains(threads) ? threads : 1,
      },
      'ai': ai,
      'mineru': input['mineru'] is Map ? input['mineru'] : def['mineru'],
      'search': input['search'] is Map ? input['search'] : def['search'],
      'translate': translate,
      if (input['selectionTranslate'] != null)
        'selectionTranslate': {
          ...(def['translate'] as Map<String, dynamic>),
          // A malformed independent choice must not turn into the default AI.
          'provider': '',
          if (input['selectionTranslate'] is Map)
            ...Map<String, dynamic>.from(input['selectionTranslate'] as Map),
        },
      'tts': tts,
    };
  }
}
