import 'dart:convert';

import 'package:anx_reader/service/config/service_endpoint.dart';

/// Converts raw preference values to a whitelisted wire representation.
/// Only a present credential field can replace a key. An empty value is an
/// explicit removal, whereas an absent field means it was not shared.
abstract final class ServiceSettingsCodec {
  static const _openai = 'onlineTtsConfig_openai';
  static const _azure = 'onlineTtsConfig_azure';
  static const _aliyun = 'onlineTtsConfig_aliyun';
  static const _search = 'localTavily';
  static const _local = 'localServiceKeys.';
  static const _voices = 'ttsVoiceModel_azure';
  static const _services = {'system', 'openai', 'azure', 'aliyun'};

  static const narrationKeys = {
    'ttsService',
    'ttsRate',
    'ttsPitch',
    _voices,
    'isSystemTts',
    'onlineTtsService',
    _openai,
    _azure,
    _aliyun,
    '$_local$_openai',
    '$_local$_azure',
    '$_local$_aliyun',
  };
  static const searchKeys = {_search, '$_local$_search'};

  static const _fields = {
    _openai: {
      'url': 'https://api.openai.com/v1/audio/speech',
      'model': 'gpt-4o-mini-tts',
      'voice': 'alloy',
      'instructions': '',
    },
    _azure: {'region': 'global'},
    _aliyun: {
      'url': 'https://nls-gateway.aliyuncs.com/stream/v1/tts',
      'voice': 'xiaoyun',
    },
    _search: {'url': 'https://api.tavily.com/search'},
  };
  static const _secrets = {
    _openai: ['key'],
    _azure: ['key'],
    _aliyun: ['appkey', 'accessKeyId', 'accessKeySecret'],
    _search: ['apiKey'],
  };
  static const _invalid = FormatException('Invalid service settings');

  static Map<String, dynamic> _read(Object? raw) {
    if (raw is String) {
      try {
        final data = jsonDecode(raw);
        if (data is Map<String, dynamic>) return data;
      } on FormatException {
        // Never propagate JSON snippets containing private data.
      }
    }
    throw _invalid;
  }

  static String _addressField(String key) => key == _azure ? 'region' : 'url';

  static Map<String, String> _config(String key, Map data,
      {required bool includeKeys, required bool local}) {
    final address = _addressField(key);
    // Remote credentials always require an explicit destination. Only local
    // providers may omit a field and implicitly use their built-in endpoint.
    if ((!local || key == _search) && data[address] is! String) throw _invalid;
    final result = <String, String>{};
    for (final entry in _fields[key]!.entries) {
      final value = data[entry.key] ?? entry.value;
      if (value is! String) throw _invalid;
      result[entry.key] = entry.key == address ? value.trim() : value;
    }
    final target = result[address]!;
    if (!switch (key) {
      _azure => validAzureRegion(target),
      _aliyun => validAliyunEndpoint(target),
      _search => tavilyEndpoint(target) != null,
      _ => validServiceAddress(target),
    }) {
      throw _invalid;
    }

    final credentials = _secrets[key]!;
    if (includeKeys && (local || credentials.any(data.containsKey))) {
      for (final field in credentials) {
        final value = local ? data[field] ?? '' : data[field];
        if (value is! String || RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
          throw _invalid;
        }
        result[field] = value;
      }
    }
    return result;
  }

  static Map<String, dynamic> encode(Map<String, dynamic> local,
      {required bool narration, required bool includeKeys}) {
    final fields = Map<String, dynamic>.of(local);
    if (narration &&
        !fields.containsKey('ttsService') &&
        fields['isSystemTts'] is bool) {
      fields['ttsService'] = fields['isSystemTts'] == false
          ? fields['onlineTtsService'] ?? 'system'
          : 'system';
    }
    return _project(fields,
        narration: narration, includeKeys: includeKeys, local: true);
  }

  static Map<String, dynamic> sanitize(Map<String, dynamic> remote,
          {required bool narration, required bool includeKeys}) =>
      _project(remote,
          narration: narration, includeKeys: includeKeys, local: false);

  static Map<String, dynamic> stripSecrets(Map<String, dynamic> remote,
          {required bool narration}) =>
      _project(remote, narration: narration, includeKeys: false, local: false);

  static Map<String, dynamic> _project(Map<String, dynamic> fields,
      {required bool narration,
      required bool includeKeys,
      required bool local}) {
    final result = <String, dynamic>{};
    for (final key in narration ? narrationKeys : searchKeys) {
      if (!fields.containsKey(key) ||
          key.startsWith(_local) ||
          key == 'onlineTtsService' ||
          key == 'isSystemTts') {
        continue;
      }
      final value = fields[key];
      if (value == null) {
        if (!local) result[key] = null;
      } else if (_fields.containsKey(key)) {
        final data = local ? _read(value) : value;
        if (data is! Map) throw _invalid;
        result[key] =
            _config(key, data, includeKeys: includeKeys, local: local);
      } else if (key == 'ttsRate' || key == 'ttsPitch') {
        if (value is! num ||
            !value.isFinite ||
            value < (key == 'ttsPitch' ? 0.5 : 0) ||
            value > 2) {
          throw _invalid;
        }
        result[key] = value.toDouble();
      } else if (key == _voices && value is String ||
          key == 'ttsService' && _services.contains(value)) {
        result[key] = value;
      } else {
        throw _invalid;
      }
    }
    return result;
  }

  /// A patch for the passed preferences. Missing objects are untouched.
  /// Only explicit nulls remove objects. Park unshared keys locally by exact
  /// destination so an address change cannot silently forward or erase them.
  static Map<String, dynamic> decode(
      Map<String, dynamic> remote, Map<String, dynamic> local,
      {required bool narration, required bool includeKeys}) {
    final patch = _project(remote,
        narration: narration, includeKeys: includeKeys, local: false);
    for (final key in _fields.keys.where(patch.containsKey)) {
      final next = patch[key] as Map<String, String>?;
      final old = local[key] == null ? null : _read(local[key]);
      final previous = old == null
          ? null
          : _config(key, old, includeKeys: true, local: true);
      final address = _addressField(key);
      final before = previous?[address];
      final after = next?[address];
      final vaultKey = '$_local$key';
      final saved = local[vaultKey] == null
          ? <String, dynamic>{}
          : _read(local[vaultKey]);
      final secrets = _secrets[key]!;
      // A local edit (including explicit removal) of the active credentials
      // takes precedence over any older parked copy for this destination.
      if (before != null) saved.remove(before);
      if (before != null &&
          before != after &&
          !(next == null ? includeKeys : next.containsKey(secrets.first)) &&
          secrets.any((field) => previous![field]!.isNotEmpty)) {
        saved[before] = {for (final field in secrets) field: previous![field]};
      }
      if (after != null) {
        final matching = before == after ? previous : saved[after];
        saved.remove(after);
        if (matching != null && matching is! Map) throw _invalid;
        for (final field in secrets) {
          final value = matching?[field] ?? '';
          if (value is! String) throw _invalid;
          next!.putIfAbsent(field, () => value);
        }
        patch[key] = jsonEncode({
          ...next!,
          if (key == _search)
            'enabled': before == after && old?['enabled'] == true,
        });
      }
      if (saved.isNotEmpty || local.containsKey(vaultKey)) {
        patch[vaultKey] = saved.isEmpty ? null : jsonEncode(saved);
      }
    }
    if (patch.containsKey('ttsService') && patch['ttsService'] == null) {
      patch['isSystemTts'] = null;
      patch['onlineTtsService'] = null;
    }
    return patch;
  }
}
