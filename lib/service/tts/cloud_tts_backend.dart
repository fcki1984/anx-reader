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
  static const _preference = 'localSyncAccount.cloudSpeechMode';
  static String? get scope => CloudServiceProfile.scope('tts');
  static String get currentId {
    final local = Prefs().ttsService;
    final id = scope;
    if (id == null) return local;
    final choice = Prefs().prefs.get(_preference);
    if (choice == '$id:system') return 'system';
    if (choice == '$id:cloud') return 'cloud';
    return getTtsService(local).isOnline ? 'cloud' : 'system';
  }

  static Future<void> select(String id) async {
    final selection = scope;
    if (selection == null || !{'system', 'cloud'}.contains(id)) {
      throw const CloudServiceException('unconfirmed_service');
    }
    await Prefs().prefs.setString(_preference, '$selection:$id');
  }

  double? _speed;
  double get speed => _speed ?? (_choice['speed'] as num?)?.toDouble() ?? 1;
  set speed(double value) => _speed = value;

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
  bool get current => scope == _scope && currentId == 'cloud';
  @override
  Map<String, dynamic> getConfig() => {'scope': scope, 'active': currentId};
  @override
  String voiceDigest(String text, double rate, double pitch) =>
      readingDigest([_scope, rate, pitch, text]);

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
          'speed': rate,
          'pitch': pitch,
          'format': 'mp3',
        },
        cancelToken: cancelToken);
  }
}
