import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_key_rotator.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _deepL = 'translateServiceConfig_deepl';

Map<String, dynamic> _connection(String id, String token) => {
      'id': id,
      'title': 'Same display name',
      'url': 'https://$id.invalid/v1',
      'protocol': 'openai',
      'model': 'old',
      'models': ['old', 'second'],
      'apiKeys': [
        if (token.isNotEmpty) {'id': 'local-key', 'key': token},
      ],
    };

Map<String, dynamic> _encode(Map<String, dynamic> local,
        {Set<String> removed = const {},
        Set<String> translations = const {}}) =>
    ProviderCredentialsCodec.encode(local,
        removedProviders: removed, removedTranslations: translations);

Map<String, dynamic> _local(List<Map<String, dynamic>> rows) =>
    {'aiProviders': jsonEncode(rows)};

List<AiProvider> _providers(Map<String, dynamic> patch) =>
    (jsonDecode(patch['aiProviders']) as List)
        .map((row) => AiProvider.fromJson(row))
        .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('provider editor removal, restart and re-add produce distinct updates',
      () async {
    final original = _local([_connection('p', 'first')]);
    SharedPreferences.setMockInitialValues(original.cast<String, Object>());
    final prefs = Prefs();
    await prefs.initPrefs();
    Map<String, dynamic> capture() => _encode({
          'aiProviders': prefs.prefs.get('aiProviders'),
        }, removed: prefs.removedAiProviders);
    final first = ProviderContainer();
    final editor = first.read(aiProvidersProvider.notifier);
    editor.deleteApiKey('p', 'local-key');
    expect(prefs.removedAiProviders, {'p'});
    final cleared = capture();
    expect(cleared['provider.p']['apiKeys'], isEmpty);
    first.dispose();

    SharedPreferences.setMockInitialValues({
      for (final k in prefs.prefs.getKeys()) k: prefs.prefs.get(k)!,
    });
    await prefs.initPrefs();
    final second = ProviderContainer();
    addTearDown(second.dispose);
    final reopened = second.read(aiProvidersProvider.notifier);
    expect(capture(), cleared);
    reopened.addApiKey('p', 'second');
    expect(prefs.removedAiProviders, isEmpty);
    final saved = ProviderCredentialsCodec.decode(capture(), original);
    expect(_providers(saved).single.currentApiKey, 'second');
    reopened.deleteProvider('p');
    expect(capture(), {'provider.p': null});
    expect(
        _providers(ProviderCredentialsCodec.decode(capture(), saved)), isEmpty);
  });

  test('same credentials ignore local IDs, clocks, defaults and permissions',
      () {
    final a = _connection('p', 'one');
    final b = {
      ...a,
      'enabled': false,
      'keyIndex': 7,
      'model': 'second',
      'createdAt': '2025-01-01',
      'updatedAt': '2025-06-01',
      'apiKeys': [
        {'id': 'other-key', 'key': 'one', 'enabled': true}
      ],
      'isBuiltin': true,
      'logoAsset': '/secret/path',
      'localChatScene.ocr': true,
      'localTavily': 'secret',
    };
    final first = _encode(_local([a]));
    expect(_encode(_local([b])), first);
    final imported = ProviderCredentialsCodec.decode(first, _local([b]));
    final provider = _providers(imported).single;
    expect(provider.enabled, isFalse);
    expect(provider.model, 'second');
    expect(provider.apiKeys.single.id, 'other-key');
    expect(_encode(imported), first);
  });

  test('same ID replaces the whole destination, protocol, catalog and keys',
      () {
    final initial = _connection('p', 'old-key');
    final other = _connection('q', 'unrelated');
    final previous = _local([initial, other]);
    final before = _providers(previous).first;
    expect(AiKeyRotator.getNextKey(before, sessionId: 's'), 'old-key');
    final updated = _connection('p', 'new-key')
      ..addAll({
        'url': 'https://changed.invalid/api',
        'protocol': 'responses',
        'model': 'new',
        'models': ['new', 'secondary'],
        'modelProtocols': {'secondary': 'openai'},
        'modelContextLimits': {'new': 64000},
        'apiKeys': [
          {'id': 'key-1', 'key': 'off', 'enabled': false},
          {'id': 'key-2', 'key': 'new-key', 'label': 'work'},
        ],
      });
    final remote = _encode(_local([updated]));
    final patch = ProviderCredentialsCodec.decode(remote, previous);
    final rows = _providers(patch);
    expect(rows.last, AiProvider.fromJson(other));
    expect(rows.first.url, 'https://changed.invalid/api');
    expect(rows.first.protocol, AiProtocol.responses);
    expect(rows.first.availableModels, ['new', 'secondary']);
    expect(rows.first.protocolFor('secondary'), AiProtocol.openai);
    expect(rows.first.modelContextLimits, {'new': 64000});
    expect(rows.first.apiKeys.last.label, 'work');
    expect(AiKeyRotator.getNextKey(rows.first, sessionId: 's'), 'new-key');
    expect(_encode(patch)['provider.p'], remote['provider.p']);
    expect(ProviderCredentialsCodec.decode(remote, patch), patch);
  });

  test('removing the last key keeps the service, removing the ID does not', () {
    final local = _local([_connection('p', 'original')]);
    final cleared = _encode(_local([_connection('p', '')]), removed: {'p'});
    expect(cleared['provider.p']['apiKeys'], isEmpty);
    final saved = ProviderCredentialsCodec.decode(cleared, local);
    expect(_providers(saved).single.hasValidKey, isFalse);
    expect(_encode(saved, removed: {'p'}), cleared);
    final deleted = _encode(_local([]), removed: {'p'});
    expect(deleted, {'provider.p': null});
    expect(ProviderCredentialsCodec.decode(deleted, saved), _local([]));
    expect(ProviderCredentialsCodec.decode({}, local), isEmpty);
    expect(_encode(local, removed: {'p'}), deleted,
        reason:
            'restoring the same ID under a different account is not an edit');
    expect(_encode(_local([])), isEmpty);
  });

  test(
      'translation fields match the three API clients and exclude other services',
      () {
    final local = {
      _deepL: jsonEncode({'api_key': 'deep', 'enabled': true}),
      'translateServiceConfig_microsoftApi':
          jsonEncode({'api_key': 'ms', 'region': 'eastus', 'url': 'secret'}),
      'translateServiceConfig_googleApi':
          jsonEncode({'api_key': 'google', 'region': 'secret'}),
      'translateServiceConfig_ai': '{"api_key":"secret"}',
      'translateServiceConfig_bingWeb': '{"api_key":"secret"}',
      'aiConfig_openai': '{"api_key":"secret"}',
      'onlineTtsConfig_openai': '{"api_key":"secret"}',
      'localTavily': '{"apiKey":"secret"}',
      'minerUApiKey': 'secret',
    };
    final wire = _encode(local);
    expect(wire, {
      'translation.deepl': {
        'api_url': 'https://api-free.deepl.com/v2/translate',
        'api_key': 'deep',
      },
      'translation.microsoftApi': {'api_key': 'ms', 'region': 'eastus'},
      'translation.googleApi': {'api_key': 'google'},
    });
    final patch = ProviderCredentialsCodec.decode(wire, {});
    expect(_encode(patch), wire);
    final removed = _encode(local, translations: {'deepl'});
    expect(removed['translation.deepl'], isNull);
    expect(removed.toString(), isNot(contains('api_key: deep')));
    expect(ProviderCredentialsCodec.decode({'translation.deepl': null}, patch),
        {_deepL: null});
  });

  test('DeepL replacement and explicit key clearing never reuse the old key',
      () {
    final local = {_deepL: '{"api_key":"old"}'};
    for (final token in ['new', '']) {
      final remote = {
        'translation.deepl': {
          'api_url': 'https://changed.invalid/translate',
          'api_key': token,
        },
      };
      final patch = ProviderCredentialsCodec.decode(remote, local);
      expect(jsonDecode(patch[_deepL]), remote['translation.deepl']);
      expect(_encode(patch), remote);
    }
  });

  test('legacy envelopes filter templates and malformed unrelated services',
      () {
    Map<String, dynamic> old(String value) => {
          'hlc': 'old',
          'entry': {'type': 'string', 'value': value},
        };
    final row = _connection('custom', 'old-key')
      ..remove('models')
      ..remove('protocol');
    final entries = {
      'aiProviders': old(jsonEncode([
        for (final item in buildDefaultAiServices())
          item.template.copyWith(url: ''),
        row,
      ])),
      _deepL: old('{"api_key":"old"}'),
      'translateServiceConfig_googleApi': old('malformed'),
      'aiConfig_openai': old('{"api_key":"deleted"}'),
    };
    final wire = ProviderCredentialsCodec.fromLegacy(entries);
    expect(wire.keys, ['provider.custom', 'translation.deepl']);
    expect(wire['provider.custom']['models'], ['old']);
    expect(wire['provider.custom']['apiKeys'].single['key'], 'old-key');
    expect(ProviderCredentialsCodec.fromLegacy({'aiProviders': old('[]')}),
        isEmpty);
    expect(_encode(ProviderCredentialsCodec.decode(wire, {})), wire);
  });

  test('migrate an old local connection only before the modern list exists',
      () async {
    SharedPreferences.setMockInitialValues({
      'aiConfig_openai': jsonEncode({
        'api_key': 'local',
        'url': 'https://own.invalid/v1',
        'model': 'personal',
      }),
    });
    final p = Prefs();
    await p.initPrefs();
    ProviderCredentialsCodec.migrateLocal();
    final migrated = loadAiProviders().single;
    expect(migrated.currentApiKey, 'local');
    expect(migrated.model, 'personal');
    expect(migrated.url, 'https://own.invalid/v1');
    await p.prefs.setString('aiProviders', '[]');
    ProviderCredentialsCodec.migrateLocal();
    expect(loadAiProviders(), isEmpty);
  });

  test('legacy per-vendor credentials must have an unambiguous destination',
      () {
    Map<String, dynamic> old(String value) => {
          'entry': {'type': 'string', 'value': value},
        };
    final legacy = {
      'aiConfig_openai': old('{"api_key":"ambiguous"}'),
      'aiConfig_claude': old('{"api_key":"legacy-secret"}'),
      'aiConfig_deepseek': old('{"api_key":"YOUR_API_KEY"}'),
      'aiConfig_other': old('{"api_key":"unknown"}'),
      'aiConfig_gemini': old('malformed'),
    };
    final wire = ProviderCredentialsCodec.fromLegacy(legacy);
    expect(wire.keys, ['provider.claude']);
    expect(wire['provider.claude']['url'],
        'https://api.anthropic.com/v1/messages');
    expect(wire['provider.claude']['apiKeys'].single['key'], 'legacy-secret');
    legacy['aiConfig_openai'] =
        old('{"api_key":"known","url":"https://explicit.invalid/v1"}');
    final explicit = ProviderCredentialsCodec.fromLegacy(legacy);
    expect(explicit['provider.openai']['url'], 'https://explicit.invalid/v1');
    expect(explicit['provider.openai']['apiKeys'].single['key'], 'known');
    for (final saved in ['[]', 'malformed']) {
      expect(
          ProviderCredentialsCodec.fromLegacy({
            ...legacy,
            'aiProviders': old(saved),
          }),
          isEmpty);
    }
  });

  test('received data cannot opt into tools, networking or any unrelated group',
      () {
    final clean = _encode(_local([_connection('p', 'key')]));
    final remote = {
      'provider.p': {
        ...clean['provider.p'] as Map,
        'enabled': true,
        'localChatScene.ocr': true,
        'allowedTools': ['web'],
        'selectedAiService': 'ignored',
        'model': 'not-installed',
        'reasoningEffort': 'high',
        'logoAsset': '/untrusted',
      },
      'translation.googleApi': {'api_key': 'testing', 'enabled': true},
      'translation.minerU': {'api_key': 'secret'},
      'syncAiApiKeys': true,
      'localTavily': {'enabled': true},
      'aiRoute_chat': 'ignored',
    };
    final local = _local([_connection('p', 'old')..['enabled'] = false]);
    final patch = ProviderCredentialsCodec.decode(remote, local);
    expect(patch.keys,
        unorderedEquals(['aiProviders', 'translateServiceConfig_googleApi']));
    expect(_providers(patch).single.enabled, isFalse);
    expect(jsonDecode(patch['translateServiceConfig_googleApi']),
        {'api_key': 'testing'});
    expect(ProviderCredentialsCodec.sanitize(remote), {
      ...clean,
      'translation.googleApi': {'api_key': 'testing'},
    });
  });

  test('invalid or incomplete objects fail without echoing credentials', () {
    final valid = _encode(_local([_connection('p', 'sensitive')]))['provider.p']
        as Map<String, dynamic>;
    final invalid = throwsA(isA<FormatException>()
        .having((e) => e.toString(), 'message', isNot(contains('sensitive'))));
    for (final row in [
      {...valid, 'id': 'other'},
      {...valid, 'url': 'https://sensitive@example.invalid'},
      {...valid, 'url': 'https://example.invalid?api_key=sensitive'},
      {...valid, 'protocol': 'unsupported'},
      {
        ...valid,
        'modelProtocols': {'old': 'unsupported'}
      },
      {
        ...valid,
        'apiKeys': [
          {'key': 'sensitive\r\n'}
        ]
      },
      {
        ...valid,
        'apiKeys': [
          {'key': 1}
        ]
      },
      {...valid}..remove('apiKeys'),
    ]) {
      expect(() => ProviderCredentialsCodec.sanitize({'provider.p': row}),
          invalid);
    }
    for (final row in [
      {'api_url': 'https://new.invalid'},
      {'api_key': 'sensitive'},
      {'api_key': 'sensitive', 'api_url': 'file:///path'},
    ]) {
      expect(
          () => ProviderCredentialsCodec.sanitize({'translation.deepl': row}),
          invalid);
    }
    for (final raw in [
      'sensitive',
      jsonEncode([valid, valid])
    ]) {
      final local = {'aiProviders': raw};
      expect(() => _encode(local), invalid);
      expect(
          () => ProviderCredentialsCodec.decode({'provider.p': valid}, local),
          invalid);
    }
  });
}
