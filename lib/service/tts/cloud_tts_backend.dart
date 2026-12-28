import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/service/tts/tts_service_provider.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/widgets.dart';

/// The system voice stays on-device. Using cloud speech must never overwrite
/// the user's local backend, credentials, or voice.
class CloudTtsProvider extends TtsServiceProvider {
  CloudTtsProvider()
      : _scope = scope!,
        _choice = CloudServiceProfile.selected('tts')!;
  final String _scope;
  final Map<String, dynamic> _choice;
  static const _preference = CloudServiceProfile.ttsModeKey;
  static String? get scope => CloudServiceProfile.scope('tts');

  static String? get _mode {
    final target = CloudServiceProfile.ttsPreferenceScope;
    if (target == null) return null;
    final choice = Prefs().prefs.get(_preference);
    for (final id in ['system', 'cloud']) {
      if (choice == '$target:$id' || choice == '$scope:$id') return id;
    }
    return null;
  }

  // A local Azure/OpenAI choice is not consent to send the book via a
  // cloud library. Preserve it for when this device stops following cloud.
  static String get currentId =>
      scope == null ? Prefs().ttsService : _mode ?? 'system';

  static bool get needsReview {
    if (scope == null) return false;
    final previous = Prefs().prefs.get(_preference);
    return previous is String && previous.endsWith(':cloud') && _mode == null;
  }

  static String get destination {
    final tts = CloudServiceProfile.selected('tts');
    return [tts?['engine'], tts?['model'], tts?['voice'], tts?['baseUrl']]
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .join(' · ');
  }

  static Future<void> select(String id) async {
    final selection = CloudServiceProfile.ttsPreferenceScope;
    if (selection == null || !{'system', 'cloud'}.contains(id)) {
      throw const CloudServiceException('unconfirmed_service');
    }
    if (!await Prefs().prefs.setString(_preference, '$selection:$id')) {
      throw const CloudServiceException('unavailable');
    }
  }

  // Temporary engine adjustments are scoped to the currently observed rate.
  // A sync can replace it while the same player is still in use.
  ({double? saved, double value})? _temporary;
  double get speed {
    final saved = Prefs().explicitTtsRate;
    if (_temporary?.saved != saved) _temporary = null;
    return _temporary?.value ??
        saved ??
        (_choice['speed'] as num?)?.toDouble() ??
        1;
  }

  set speed(double value) {
    final saved = Prefs().explicitTtsRate;
    _temporary = saved == value ? null : (saved: saved, value: value);
  }

  // Match the cloud speech adapter: neither chat audio nor grok-voice
  // accepts a synthesis speed. The player applies it to the original clip.
  late final bool rateOnPlayer = _choice['engine'] == 'openai' &&
      ((Uri.tryParse(_choice['baseUrl'] ?? '')?.path ?? '')
              .replaceFirst(RegExp(r'/+$'), '')
              .endsWith('/chat/completions') ||
          (_choice['model'] ?? '')
              .toString()
              .toLowerCase()
              .startsWith('grok-voice'));

  @override
  TtsService get service => switch (_choice['engine']) {
        'azure' => TtsService.azure,
        'aliyun' => TtsService.aliyun,
        _ => TtsService.openai,
      };
  @override
  String getLabel(BuildContext context) =>
      '${L10n.of(context).cloudServicesTitle} · ${_choice['engine']} · ${getSelectedVoice()}';
  @override
  String getSelectedVoice() => _choice['voice'] as String? ?? '';
  bool get current =>
      scope == _scope &&
      currentId == 'cloud' &&
      !CloudServiceProfile.changed('tts');
  @override
  Map<String, dynamic> getConfig() => {'scope': scope, 'active': currentId};
  @override
  String voiceDigest(String text, double rate, double pitch) => readingDigest([
        _scope,
        if (_choice['instructionsHash'] case String hash) hash,
        rateOnPlayer ? 1.0 : rate,
        pitch,
        text
      ]);

  @override
  Future<Uint8List> speak(String text, String? voice, double rate, double pitch,
      {CancelToken? cancelToken}) {
    if (!current) {
      throw const CloudServiceException('services_changed', 409);
    }
    return CloudServiceProfile.client('tts').bytes(
        '/api/tts/synthesize',
        {
          'text': text,
          'voice': getSelectedVoice(),
          'speed': rateOnPlayer ? 1.0 : rate,
          'pitch': pitch,
          'format': 'mp3',
        },
        cancelToken: cancelToken);
  }
}
