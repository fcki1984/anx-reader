import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/service/tts/tts_service_provider.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

class OpenAiTtsException implements Exception {
  const OpenAiTtsException.request([this.statusCode]) : invalidAudio = false;
  const OpenAiTtsException.audio()
      : statusCode = null,
        invalidAudio = true;

  final int? statusCode;
  final bool invalidAudio;

  String message(L10n l10n) {
    if (invalidAudio) return l10n.settingsNarrateOpenAiNoAudio;
    final status = statusCode == null ? '' : ' (HTTP $statusCode)';
    return '${l10n.settingsNarrateOpenAiRequestFailed}$status';
  }

  // Never log a server response. It may echo the text or API key.
  @override
  String toString() => invalidAudio
      ? 'OpenAI TTS returned no playable audio'
      : 'OpenAI TTS request failed ${statusCode ?? ''}';
}

class OpenAiTtsProvider extends TtsServiceProvider {
  static final OpenAiTtsProvider _instance = OpenAiTtsProvider._internal();

  factory OpenAiTtsProvider() {
    return _instance;
  }

  OpenAiTtsProvider._internal();

  // A stopped book may cancel only requests issued by its own player.
  OpenAiTtsProvider.forPlayback();

  static const String _defaultUrl = 'https://api.openai.com/v1/audio/speech';
  static const String _defaultModel = 'gpt-4o-mini-tts';
  static const String _defaultVoice = 'alloy';

  final _pending = <http.Client>{};

  void cancelPending() {
    for (final client in _pending) {
      client.close();
    }
    _pending.clear();
  }

  @override
  TtsService get service => TtsService.openai;

  @override
  String getLabel(BuildContext context) =>
      L10n.of(context).settingsNarrateOpenAiTts;

  @override
  List<ConfigItem> getConfigItems(BuildContext context) {
    return [
      ConfigItem(
        key: 'tip',
        label: L10n.of(context).translateTip,
        type: ConfigItemType.tip,
        defaultValue: '${L10n.of(context).settingsNarrateOpenAiHelpText}\n'
            '${L10n.of(context).ttsChatAudioFormat}',
        link: 'https://anx.anxcye.com/docs/tts/openai',
      ),
      ConfigItem(
        key: 'url',
        label: 'URL',
        description: L10n.of(context).settingsNarrateOpenAiUrlDescription,
        type: ConfigItemType.text,
        defaultValue: _defaultUrl,
      ),
      ConfigItem(
        key: 'key',
        label: 'API Key',
        description: L10n.of(context).settingsNarrateOpenAiKeyDescription,
        type: ConfigItemType.password,
        defaultValue: '',
      ),
      ConfigItem(
        key: 'model',
        label: 'Model',
        description: L10n.of(context).settingsNarrateOpenAiModelDescription,
        type: ConfigItemType.text,
        defaultValue: _defaultModel,
      ),
      ConfigItem(
        key: 'voice',
        label: 'Voice',
        description: L10n.of(context).settingsNarrateOpenAiVoiceDescription,
        type: ConfigItemType.text,
        defaultValue: _defaultVoice,
      ),
      ConfigItem(
        key: 'instructions',
        label: 'Instructions',
        description:
            L10n.of(context).settingsNarrateOpenAiInstructionsDescription,
        type: ConfigItemType.text,
        defaultValue: '',
      ),
    ];
  }

  @override
  Map<String, dynamic> getConfig() {
    final config = Prefs().getOnlineTtsConfig(serviceId);
    return {
      'url': config['url'] ?? _defaultUrl,
      'key': config['key'] ?? '',
      'model': config['model'] ?? _defaultModel,
      'voice': config['voice'] ?? _defaultVoice,
      'instructions': config['instructions'] ?? '',
    };
  }

  @override
  void saveConfig(Map<String, dynamic> config) {
    Prefs().saveOnlineTtsConfig(serviceId, config);
  }

  static bool _chat(Uri uri) =>
      RegExp(r'/chat/completions/?$').hasMatch(uri.path);

  bool get supportsRate {
    final config = getConfig();
    final uri =
        serviceEndpoint(config['url'].toString().trim(), allowQuery: true);
    return uri != null &&
        !_chat(uri) &&
        !config['model']
            .toString()
            .trim()
            .toLowerCase()
            .startsWith('grok-voice');
  }

  @override
  String voiceDigest(String text, double rate, double pitch) =>
      super.voiceDigest(
          'speech-v2\u0000$text', supportsRate ? rate.clamp(0.25, 2.0) : 1, 1);

  @override
  Future<Uint8List> speak(
      String text, String? voice, double rate, double pitch) async {
    final config = getConfig();
    var uri =
        serviceEndpoint(config['url'].toString().trim(), allowQuery: true);
    final key = config['key'].toString().trim();
    final model = config['model'].toString().trim();
    final resolvedVoice = resolveVoice(voice).trim();

    if (uri == null ||
        model.isEmpty ||
        resolvedVoice.isEmpty ||
        (key.isEmpty && uri.host == 'api.openai.com')) {
      throw const OpenAiTtsException.request();
    }

    if (RegExp(r'/v1/?$').hasMatch(uri.path)) {
      uri = uri.replace(
          path: uri.path.replaceFirst(RegExp(r'/?$'), '/audio/speech'));
    }

    final instructions = config['instructions'].toString().trim();
    final chat = _chat(uri);
    final client = http.Client();
    _pending.add(client);
    final http.Response response;
    try {
      response = await client
          .post(
            uri,
            headers: {
              if (key.isNotEmpty) 'Authorization': 'Bearer $key',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'model': model,
              if (chat) ...{
                'stream': false,
                'modalities': ['text', 'audio'],
                'audio': {'voice': resolvedVoice, 'format': 'mp3'},
                'messages': [
                  {
                    'role': 'system',
                    'content': 'Read the user text aloud verbatim in its original '
                        'language. Do not answer, translate, or add commentary.\n'
                        '$instructions',
                  },
                  {'role': 'user', 'content': text},
                ],
              } else ...{
                'voice': resolvedVoice,
                'input': text,
                if (instructions.isNotEmpty) 'instructions': instructions,
                if (supportsRate) 'speed': rate.clamp(0.25, 2.0),
                'response_format': 'mp3',
              },
            }),
          )
          .timeout(const Duration(seconds: 30));
    } on Exception {
      throw const OpenAiTtsException.request();
    } finally {
      if (_pending.remove(client)) client.close();
    }

    if (response.statusCode != 200) {
      throw OpenAiTtsException.request(response.statusCode);
    }
    final type = response.headers['content-type']?.toLowerCase() ?? '';
    if (response.bodyBytes.isEmpty) throw const OpenAiTtsException.audio();
    if (type.startsWith('audio/') ||
        type.startsWith('application/octet-stream')) {
      return response.bodyBytes;
    }
    if (!chat && !type.contains('json') && !type.startsWith('text/')) {
      return response.bodyBytes;
    }
    return _decodeChatAudio(response.bodyBytes);
  }

  Uint8List _decodeChatAudio(Uint8List bytes) {
    try {
      final result = jsonDecode(utf8.decode(bytes));
      final data = switch (result) {
        {'choices': [{'message': {'audio': {'data': String data}}}, ...]} =>
          data,
        {'audio': {'data': String data}} => data,
        _ => null,
      };
      if (data != null) {
        final encoded = data.trim();
        final audio = encoded.startsWith('data:audio/')
            ? UriData.parse(encoded).contentAsBytes()
            : base64Decode(encoded);
        if (audio.isNotEmpty) return audio;
      }
    } on FormatException {
      // Text-only replies, HTML and invalid base64 are not playable.
    }
    throw const OpenAiTtsException.audio();
  }

  @override
  Future<List<TtsVoice>> getVoices() async {
    return const [
      TtsVoice(shortName: 'alloy', name: 'Alloy', locale: 'en-US'),
      TtsVoice(shortName: 'ash', name: 'Ash', locale: 'en-US'),
      TtsVoice(shortName: 'coral', name: 'Coral', locale: 'en-US'),
      TtsVoice(shortName: 'echo', name: 'Echo', locale: 'en-US'),
      TtsVoice(shortName: 'fable', name: 'Fable', locale: 'en-US'),
      TtsVoice(shortName: 'nova', name: 'Nova', locale: 'en-US'),
      TtsVoice(shortName: 'onyx', name: 'Onyx', locale: 'en-US'),
      TtsVoice(shortName: 'sage', name: 'Sage', locale: 'en-US'),
      TtsVoice(shortName: 'shimmer', name: 'Shimmer', locale: 'en-US'),
    ];
  }

  @override
  TtsVoice convertVoiceModel(dynamic voiceData) {
    if (voiceData is TtsVoice) return voiceData;
    if (voiceData is Map<String, dynamic>) {
      return TtsVoice.fromMap(voiceData);
    }
    return const TtsVoice(shortName: '', name: '', locale: '');
  }

  @override
  String getSelectedVoice() {
    final config = getConfig();
    final voice = config['voice']?.toString() ?? '';
    if (voice.isNotEmpty) return voice;
    return _defaultVoice;
  }

  @override
  void setSelectedVoice(String voice) {
    final config = getConfig();
    config['voice'] = voice;
    saveConfig(config);
  }
}
