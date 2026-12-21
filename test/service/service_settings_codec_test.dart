import 'dart:convert';

import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/sync/v2/service_settings_codec.dart';
import 'package:flutter_test/flutter_test.dart';

const _search = 'localTavily';
const _azure = 'onlineTtsConfig_azure';
const _openai = 'onlineTtsConfig_openai';
const _aliyun = 'onlineTtsConfig_aliyun';

Map<String, dynamic> _apply(
    Map<String, dynamic> local, Map<String, dynamic> wire,
    {bool narration = false, bool keys = false}) {
  final patch = ServiceSettingsCodec.decode(wire, local,
      narration: narration, includeKeys: keys);
  return {...local, ...patch}..removeWhere((_, value) => value == null);
}

void main() {
  final local = {
    'ttsRate': 1.2,
    'ttsPitch': 0.9,
    'ttsVolume': 0.2,
    'ttsService': 'azure',
    'ttsVoiceModel_system': '/private/path',
    'ttsVoiceModel_azure': 'en-US-JennyNeural',
    'ttsVoiceModel_openai': 'obsolete',
    _azure: jsonEncode({'region': 'eastus', 'key': 'secret-azure'}),
    _openai: jsonEncode({
      'url': 'https://proxy.example/chat/completions/?v=2',
      'model': 'speech',
      'voice': 'ara',
      'instructions': 'slow',
      'key': 'secret-openai',
      'headers': 'private',
    }),
    _aliyun: jsonEncode({
      'voice': 'xiaoyun',
      'accessKeyId': 'secret-id',
      'accessKeySecret': 'secret-aliyun',
      'appkey': 'secret-app',
      'token': 'private',
    }),
    _search: jsonEncode({
      'enabled': true,
      'apiKey': 'secret-tavily',
      'url': 'https://search.test/a',
      'extra': 'private',
    }),
    'localServiceKeys.$_search': jsonEncode({
      'https://different.test': {'apiKey': 'private'},
    }),
    'aiProviders': 'private',
  };

  test('address validation retains supported gateways and rejects credentials',
      () {
    for (final url in [
      'https://proxy.example/v1?tenant=demo',
      'http://localhost:9000/v1',
      'https://[::1]:9443/',
      'https://host/path/?v=2'
    ]) {
      expect(validServiceAddress(url), isTrue, reason: url);
    }
    for (final url in [
      'file:///tmp',
      'relative',
      'https://host:0',
      'https://host:65536',
      'https://bad host',
      'https://user:pass@host',
      'https://host?key=private',
      'https://host#secret',
      r'https://host\bad',
      'https://proxy%40host',
      'https://'
    ]) {
      expect(validServiceAddress(url), isFalse, reason: url);
    }
    expect(validAzureRegion('westus2'), isTrue);
    expect(validAzureRegion('host.invalid/path'), isFalse);
    expect(validAliyunEndpoint('https://host/stream/v1/tts'), isFalse);
    expect(tavilyEndpoint('http://search.test'), isNull);
    expect(tavilyEndpoint('http://127.0.0.1:8089/v1/')?.path, '/v1/search');
  });

  for (final narration in [true, false]) {
    for (final keys in [true, false]) {
      test(
          'strict field allowlist and round trip narration=$narration keys=$keys',
          () {
        Map<String, dynamic> encode(Map<String, dynamic> item) =>
            ServiceSettingsCodec.encode(item,
                narration: narration, includeKeys: keys);
        final wire = encode(local);
        final body = jsonEncode(wire);
        expect(body, isNot(contains('private')));
        expect(body, isNot(contains('obsolete')));
        expect(body, isNot(contains('enabled')));
        expect(body, isNot(contains('ttsVolume')));
        expect(body.contains('secret-tavily'), !narration && keys);
        expect(body.contains('secret-azure'), narration && keys);
        expect(body.contains('secret-id'), narration && keys);
        expect(body.contains('secret-aliyun'), narration && keys);
        expect(body.contains('secret-app'), narration && keys);
        expect(body.contains('secret-openai'), narration && keys);
        expect(wire.containsKey(_search), !narration);
        if (narration) {
          expect(wire[_openai]['voice'], 'ara');
          expect(wire[_aliyun]['voice'], 'xiaoyun');
          expect(wire['ttsVoiceModel_azure'], 'en-US-JennyNeural');
        }
        final restored =
            _apply({}, jsonDecode(body), narration: narration, keys: keys);
        if (!narration) expect(jsonDecode(restored[_search])['enabled'], false);
        expect(encode(restored), wire);
        final clean = ServiceSettingsCodec.stripSecrets(
            {...wire, 'aiProviders': 'private'},
            narration: narration);
        expect(
            clean,
            ServiceSettingsCodec.encode(local,
                narration: narration, includeKeys: false));
        expect(jsonEncode(clean), isNot(contains('secret')));
      });
    }
  }

  test(
      'disabled credential sync preserves exact-address keys, even after restart',
      () {
    final moved = _apply(local, {
      _search: {
        'url': 'https://search.test/b',
        'enabled': true,
        'apiKey': 'foreign'
      },
    });
    expect(jsonDecode(moved[_search]), {
      'url': 'https://search.test/b',
      'enabled': false,
      'apiKey': '',
    });
    final back = _apply(jsonDecode(jsonEncode(moved)), {
      _search: {'url': 'https://search.test/a'},
    });
    expect(jsonDecode(back[_search]), {
      'url': 'https://search.test/a',
      'enabled': false,
      'apiKey': 'secret-tavily',
    });
    final same = _apply(
        local,
        {
          _search: {'url': 'https://search.test/a', 'enabled': false},
        },
        keys: true);
    expect(jsonDecode(same[_search])['apiKey'], 'secret-tavily');
    expect(jsonDecode(same[_search])['enabled'], true);
    final deleted = _apply(local, {_search: null});
    expect(deleted, isNot(contains(_search)));
    expect(
        jsonDecode(_apply(deleted, {
          _search: {'url': 'https://search.test/a'},
        })[_search])['apiKey'],
        'secret-tavily');
  });

  test('a removed local key cannot reappear from a stale parked copy', () {
    final state = {
      _search: jsonEncode(
          {'url': 'https://first.example', 'enabled': false, 'apiKey': ''}),
      'localServiceKeys.$_search': jsonEncode({
        'https://first.example': {'apiKey': 'old'},
      }),
    };
    final moved = _apply(state, {
      _search: {'url': 'https://other.example'}
    });
    final restored = _apply(moved, {
      _search: {'url': 'https://first.example'}
    });
    expect(jsonDecode(restored[_search])['apiKey'], isEmpty);
  });

  test('explicit key replacement and removal win only with permission', () {
    for (final replacement in ['new-key', '']) {
      final wire = {
        _azure: {'region': 'eastus', 'key': replacement},
        _search: {'url': 'https://search.test/a', 'apiKey': replacement},
      };
      for (final enabled in [true, false]) {
        final tts = _apply(local, wire, narration: true, keys: enabled);
        final search = _apply(local, wire, keys: enabled);
        expect(jsonDecode(tts[_azure])['key'],
            enabled ? replacement : 'secret-azure');
        expect(jsonDecode(search[_search])['apiKey'],
            enabled ? replacement : 'secret-tavily');
      }
    }
    final deleted = _apply(local, {_azure: null}, narration: true, keys: true);
    expect(deleted, isNot(contains(_azure)));
    expect(deleted, isNot(contains('localServiceKeys.$_azure')));
  });

  test('voice, region, endpoint and the three Aliyun fields stay paired', () {
    final moved = _apply(
        local,
        {
          _azure: {'region': 'westus'},
          _openai: {'url': 'https://other.example/speech'},
          _aliyun: {
            'url': 'https://nls-gateway-cn-beijing.aliyuncs.com/stream/v1/tts'
          },
        },
        narration: true);
    for (final key in [_azure, _openai, _aliyun]) {
      expect(moved[key], isNot(contains('secret')));
    }
    final original =
        ServiceSettingsCodec.encode(local, narration: true, includeKeys: false);
    final restored = _apply(moved, original, narration: true);
    expect(
        ServiceSettingsCodec.encode(restored,
            narration: true, includeKeys: true),
        ServiceSettingsCodec.encode(local, narration: true, includeKeys: true));
  });

  test('legacy engine selection migrates without volume or system voice', () {
    expect(
        ServiceSettingsCodec.encode({
          'isSystemTts': false,
          'onlineTtsService': 'openai',
          'ttsVolume': 0.7,
        }, narration: true, includeKeys: true),
        {'ttsService': 'openai'});
    expect(_apply({}, {'ttsService': 'openai'}, narration: true),
        {'ttsService': 'openai'});
    expect(
        _apply({
          'isSystemTts': false,
          'onlineTtsService': 'azure'
        }, {
          'ttsService': null
        }, narration: true),
        isEmpty);
  });

  test('invalid settings fail closed without quoting private input', () {
    for (final bad in [
      {
        _search: {'apiKey': 'secret'}
      },
      {
        _search: {'url': 'https://search.test/?key=secret'}
      },
      {
        _azure: {'region': 'bad/path', 'key': 'secret'}
      },
      {
        _openai: {'url': 'https://a', 'key': 'secret\nmore'}
      },
      {
        _aliyun: {
          'url': 'https://nls-gateway.aliyuncs.com/stream/v1/tts',
          'appkey': 'secret'
        }
      },
      {'ttsService': 'unavailable'},
      {'ttsRate': double.infinity},
      {'ttsPitch': -1},
    ]) {
      expect(
          () =>
              _apply({}, bad, narration: !bad.containsKey(_search), keys: true),
          throwsA(isA<FormatException>().having(
              (e) => e.toString(), 'message', isNot(contains('secret')))));
    }
    expect(
        () => ServiceSettingsCodec.encode({_search: '{"apiKey":"secret"'},
            narration: false, includeKeys: true),
        throwsA(isA<FormatException>().having(
            (e) => e.toString(), 'message', isNot(contains('secret')))));
  });
}
