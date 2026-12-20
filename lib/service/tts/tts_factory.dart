import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_service.dart';

class TtsFactory {
  static final _instance = TtsFactory._internal();
  factory TtsFactory() => _instance;
  TtsFactory._internal();

  BaseTts? _currentTts;
  TtsService? _service;

  /// A sync can change the preference without going through the settings UI.
  /// The handler retains the playing instance until that narration ends.
  BaseTts get current {
    final service = getTtsService(Prefs().ttsService);
    if (_service != service) {
      _currentTts =
          service == TtsService.system ? SystemTts() : OnlineTts(service);
      _service = service;
    }
    return _currentTts!;
  }
}
