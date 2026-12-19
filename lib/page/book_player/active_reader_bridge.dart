import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';

/// Minimal reader bridge allowing shared services (Notes list, Bookmarks, TTS)
/// to interact with whichever reader is currently active (EPUB or native PDF)
/// without coupling every caller directly to `GlobalKey<EpubPlayerState>`.
abstract class ActiveReaderBridge {
  Book get book;
  String get chapterTitle;

  void goToLocation(String location);
  void removeAnnotation(String location, {Object? id, String? type});

  Future<void> initTts({String? fromLocation});
  void ttsStop();
  Future<String> ttsPrepare();
  Future<String> ttsNext();
  Future<String> ttsPrev();
  Future<String> ttsPrevSection();
  Future<String> ttsNextSection();
  Future<List<TtsSentence>> ttsCollectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  });
  Future<void> ttsHighlightByLocation(String location);
}

class ActiveReaderRegistry {
  const ActiveReaderRegistry._();

  static ActiveReaderBridge? _current;

  static ActiveReaderBridge? get current => _current;

  static void attach(ActiveReaderBridge reader) {
    _current = reader;
  }

  static void detach(ActiveReaderBridge reader) {
    if (identical(_current, reader)) {
      _current = null;
    }
  }
}
