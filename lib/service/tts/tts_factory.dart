import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_service.dart';

class TtsFactory {
  static final _instance = TtsFactory._internal();
  factory TtsFactory() => _instance;
  TtsFactory._internal();

  BaseTts? _currentTts;
  (String, String?)? _service;

  /// A sync can change the preference without going through the settings UI.
  /// The handler retains the playing instance until that narration ends.
  BaseTts get current {
    final id = CloudTtsProvider.currentId;
    final key = (id, CloudTtsProvider.scope);
    if (_service != key) {
      final service = getTtsService(id);
      _currentTts = id == 'cloud' && key.$2 != null
          ? OnlineTts()
          : service == TtsService.system
              ? SystemTts()
              : OnlineTts(service);
      _service = key;
    }
    return _currentTts!;
  }
}
