import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'tts_providers.g.dart';

@riverpod
class TtsService extends _$TtsService {
  @override
  String build() {
    final prefs = Prefs();
    void refresh() {
      if (state != prefs.ttsService) state = prefs.ttsService;
    }

    prefs.addListener(refresh);
    ref.onDispose(() => prefs.removeListener(refresh));
    return prefs.ttsService;
  }
}

@riverpod
Future<List<TtsVoice>> ttsVoices(Ref ref) async {
  ref.watch(ttsServiceProvider);
  final tts = TtsFactory().current;
  return await tts.getVoices();
}

@riverpod
class OnlineTtsConfig extends _$OnlineTtsConfig {
  @override
  Map<String, dynamic> build(String serviceId) {
    final prefs = Prefs();
    void refresh() {
      final config = prefs.getOnlineTtsConfig(serviceId);
      if (!mapEquals(config, state)) state = config;
    }

    prefs.addListener(refresh);
    ref.onDispose(() => prefs.removeListener(refresh));
    return prefs.getOnlineTtsConfig(serviceId);
  }

  void updateConfig(String key, dynamic value) {
    final current = Map<String, dynamic>.from(state);
    current[key] = value;
    replaceConfig(current);
  }

  void replaceConfig(Map<String, dynamic> current) {
    if (mapEquals(current, state)) return;
    Prefs().saveOnlineTtsConfig(serviceId, current);
    state = current;
  }
}
