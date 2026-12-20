import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:pdfrx/pdfrx.dart';

class PdfSentenceSpan {
  const PdfSentenceSpan({
    required this.pageNumber,
    required this.start,
    required this.end,
    required this.text,
  });

  final int pageNumber;
  final int start;
  final int end;
  final String text;

  String get cfi => PdfLocator.encodeSelectionAnchor(
        startPage: pageNumber,
        startOffset: start,
        endOffset: end,
      );

  TtsSentence toTtsSentence() => TtsSentence(text: text, cfi: cfi);
}

/// Bridges PDF structured text (`PdfPage.loadStructuredText`) to Anx Reader's
/// `TtsHandler` / `SystemTts` / `OnlineTts` pipeline.
///
/// Key guarantees:
/// - Shares `PdfAnnotationManager`'s bounded structured-text cache so sentence
///   indices align 1:1 with visual highlights.
/// - Automatically advances across pages and gracefully skips image-only
///   scanned pages (bounded by [_maxConsecutiveEmptyPages] so a 100% scanned
///   PDF stops cleanly instead of spinning forever).
class PdfTtsAdapter {
  PdfTtsAdapter({
    required this.annotationManager,
    required this.getDocument,
    required this.getCurrentPage,
    required this.onGoToPage,
    required this.onEnsureRectVisible,
  });

  final PdfAnnotationManager annotationManager;
  final PdfDocument? Function() getDocument;
  final int Function() getCurrentPage;
  final Future<void> Function(int pageNumber) onGoToPage;
  final Future<void> Function(int pageNumber, PdfRect rect) onEnsureRectVisible;

  static const int _maxConsecutiveEmptyPages = 20;

  int _generation = 0;
  int _pageNumber = 1;
  List<PdfSentenceSpan> _sentences = const [];
  int _sentenceIndex = -1;

  Future<String> init({String? fromLocation}) async {
    final generation = ++_generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return '';

    int targetPage = getCurrentPage().clamp(1, doc.pages.length);
    int? targetOffset;

    if (fromLocation != null && fromLocation.isNotEmpty) {
      final sel = PdfLocator.decodeSelectionAnchor(
        fromLocation,
        maxPage: doc.pages.length,
      );
      if (sel != null) {
        targetPage = sel.startPage;
        targetOffset = sel.startOffset;
      } else {
        final parsedPage = PdfLocator.extractPageNumber(
          fromLocation,
          maxPage: doc.pages.length,
        );
        if (parsedPage != null) targetPage = parsedPage;
      }
    }

    final loaded = await _loadPageWithForwardSkip(targetPage, doc.pages.length);
    if (generation != _generation) return '';
    if (!loaded || _sentences.isEmpty) {
      annotationManager.setTtsHighlight(null);
      return '';
    }

    if (targetOffset != null && _pageNumber == targetPage) {
      final idx = _sentences.indexWhere((s) => s.end > targetOffset!);
      _sentenceIndex = idx >= 0 ? idx : 0;
    } else {
      _sentenceIndex = 0;
    }

    return _syncHighlightAndViewport();
  }

  void stop() {
    _generation++;
    _sentences = const [];
    _sentenceIndex = -1;
    annotationManager.setTtsHighlight(null);
  }

  Future<String> prepare() async {
    if (_sentences.isEmpty || _sentenceIndex < 0) {
      return await init();
    }
    if (_sentenceIndex + 1 < _sentences.length) {
      return _sentences[_sentenceIndex + 1].text;
    }
    final doc = getDocument();
    if (doc == null) return '';
    final nextSentences = await _peekNextNonEmptyPage(
      _pageNumber + 1,
      doc.pages.length,
    );
    return nextSentences.isNotEmpty ? nextSentences.first.text : '';
  }

  Future<String> next() async {
    final generation = _generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return '';

    if (_sentences.isEmpty || _sentenceIndex < 0) {
      return await init();
    }

    if (_sentenceIndex + 1 < _sentences.length) {
      _sentenceIndex++;
      return _syncHighlightAndViewport();
    }

    // Advance to next non-empty page.
    final loaded =
        await _loadPageWithForwardSkip(_pageNumber + 1, doc.pages.length);
    if (generation != _generation || !loaded || _sentences.isEmpty) return '';
    _sentenceIndex = 0;
    await onGoToPage(_pageNumber);
    if (generation != _generation) return '';
    return _syncHighlightAndViewport();
  }

  Future<String> prev() async {
    final generation = _generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return '';

    if (_sentences.isEmpty || _sentenceIndex < 0) {
      return await init();
    }

    if (_sentenceIndex > 0) {
      _sentenceIndex--;
      return _syncHighlightAndViewport();
    }

    // Step backward to previous non-empty page.
    final loaded = await _loadPageWithBackwardSkip(_pageNumber - 1);
    if (generation != _generation || !loaded || _sentences.isEmpty) return '';
    _sentenceIndex = _sentences.length - 1;
    await onGoToPage(_pageNumber);
    if (generation != _generation) return '';
    return _syncHighlightAndViewport();
  }

  Future<String> nextSection() async {
    final generation = _generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return '';
    final target = (_pageNumber + 1).clamp(1, doc.pages.length);
    final loaded = await _loadPageWithForwardSkip(target, doc.pages.length);
    if (generation != _generation || !loaded || _sentences.isEmpty) return '';
    _sentenceIndex = 0;
    await onGoToPage(_pageNumber);
    if (generation != _generation) return '';
    return _syncHighlightAndViewport();
  }

  Future<String> prevSection() async {
    final generation = _generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return '';
    final target = (_pageNumber - 1).clamp(1, doc.pages.length);
    final loaded = await _loadPageWithBackwardSkip(target);
    if (generation != _generation || !loaded || _sentences.isEmpty) return '';
    _sentenceIndex = 0;
    await onGoToPage(_pageNumber);
    if (generation != _generation) return '';
    return _syncHighlightAndViewport();
  }

  Future<List<TtsSentence>> collectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) async {
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return const [];
    if (_sentences.isEmpty || _sentenceIndex < 0) {
      await init();
      if (_sentences.isEmpty) return const [];
    }

    final result = <TtsSentence>[];
    int startIdx = includeCurrent ? _sentenceIndex : _sentenceIndex + offset;
    int page = _pageNumber;
    List<PdfSentenceSpan> spans = _sentences;
    int emptySkipped = 0;

    while (result.length < count) {
      if (startIdx >= 0 && startIdx < spans.length) {
        result.add(spans[startIdx].toTtsSentence());
        startIdx++;
        continue;
      }
      page++;
      if (page > doc.pages.length ||
          emptySkipped >= _maxConsecutiveEmptyPages) {
        break;
      }
      final pageText = await annotationManager.loadPageStructuredText(page);
      spans = pageText == null
          ? const <PdfSentenceSpan>[]
          : splitStructuredTextIntoSentences(page, pageText.fullText);
      if (spans.isEmpty) {
        emptySkipped++;
      } else {
        emptySkipped = 0;
      }
      startIdx = 0;
    }

    return result;
  }

  Future<void> highlightByLocation(String location) async {
    final generation = _generation;
    final doc = getDocument();
    if (doc == null) return;
    final anchor = PdfLocator.decodeSelectionAnchor(
      location,
      maxPage: doc.pages.length,
    );
    if (anchor == null) return;

    if (anchor.startPage != _pageNumber) {
      await onGoToPage(anchor.startPage);
      if (generation != _generation) return;
    }
    annotationManager.setTtsHighlight(anchor);
    final rect = await annotationManager.resolveFirstRectForAnchor(anchor);
    if (rect != null && generation == _generation) {
      await onEnsureRectVisible(anchor.startPage, rect);
    }
  }

  Future<bool> _loadPageWithForwardSkip(int startPage, int pageCount) async {
    final generation = _generation;
    int page = startPage;
    int emptyCount = 0;
    while (page <= pageCount && emptyCount < _maxConsecutiveEmptyPages) {
      final pageText = await annotationManager.loadPageStructuredText(page);
      if (generation != _generation) return false;
      final spans = pageText == null
          ? const <PdfSentenceSpan>[]
          : splitStructuredTextIntoSentences(page, pageText.fullText);
      if (spans.isNotEmpty) {
        _pageNumber = page;
        _sentences = spans;
        return true;
      }
      emptyCount++;
      page++;
    }
    return false;
  }

  Future<bool> _loadPageWithBackwardSkip(int startPage) async {
    final generation = _generation;
    int page = startPage;
    int emptyCount = 0;
    while (page >= 1 && emptyCount < _maxConsecutiveEmptyPages) {
      final pageText = await annotationManager.loadPageStructuredText(page);
      if (generation != _generation) return false;
      final spans = pageText == null
          ? const <PdfSentenceSpan>[]
          : splitStructuredTextIntoSentences(page, pageText.fullText);
      if (spans.isNotEmpty) {
        _pageNumber = page;
        _sentences = spans;
        return true;
      }
      emptyCount++;
      page--;
    }
    return false;
  }

  Future<List<PdfSentenceSpan>> _peekNextNonEmptyPage(
    int startPage,
    int pageCount,
  ) async {
    int page = startPage;
    int emptyCount = 0;
    while (page <= pageCount && emptyCount < _maxConsecutiveEmptyPages) {
      final pageText = await annotationManager.loadPageStructuredText(page);
      final spans = pageText == null
          ? const <PdfSentenceSpan>[]
          : splitStructuredTextIntoSentences(page, pageText.fullText);
      if (spans.isNotEmpty) return spans;
      emptyCount++;
      page++;
    }
    return const <PdfSentenceSpan>[];
  }

  Future<String> _syncHighlightAndViewport() async {
    final generation = _generation;
    if (_sentenceIndex < 0 || _sentenceIndex >= _sentences.length) return '';
    final current = _sentences[_sentenceIndex];
    final anchor = PdfSelectionAnchor(
      startPage: current.pageNumber,
      startOffset: current.start,
      endPage: current.pageNumber,
      endOffset: current.end,
    );
    annotationManager.setTtsHighlight(anchor);
    final rect = await annotationManager.resolveFirstRectForAnchor(anchor);
    if (rect != null && generation == _generation) {
      await onEnsureRectVisible(current.pageNumber, rect);
    }
    return generation == _generation ? current.text : '';
  }

  /// Splits structured page text into speakable sentences while preserving exact
  /// `[start, end)` indices in `fullText`.
  static List<PdfSentenceSpan> splitStructuredTextIntoSentences(
    int pageNumber,
    String fullText,
  ) {
    if (fullText.trim().isEmpty) return const <PdfSentenceSpan>[];

    final spans = <PdfSentenceSpan>[];
    final boundaryRe = RegExp(r'[。！？!?\n]+|(?<=\.)\s+');
    int cursor = 0;

    void emitRange(int start, int end) {
      int s = start;
      int e = end;
      while (s < e && fullText[s].trim().isEmpty) {
        s++;
      }
      while (e > s && fullText[e - 1].trim().isEmpty) {
        e--;
      }
      if (e <= s) return;
      final normalized =
          fullText.substring(s, e).replaceAll(RegExp(r'\s+'), ' ').trim();
      if (normalized.isEmpty) return;
      spans.add(
        PdfSentenceSpan(
          pageNumber: pageNumber,
          start: s,
          end: e,
          text: normalized,
        ),
      );
    }

    for (final match in boundaryRe.allMatches(fullText)) {
      emitRange(cursor, match.end);
      cursor = match.end;
    }
    if (cursor < fullText.length) {
      emitRange(cursor, fullText.length);
    }
    return spans;
  }
}
