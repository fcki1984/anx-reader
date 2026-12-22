import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:pdfrx/pdfrx.dart';

class PdfSentenceSpan {
  const PdfSentenceSpan({
    required this.pageNumber,
    required this.start,
    required this.end,
    required this.text,
    this.hasNativePosition = true,
  });

  final int pageNumber;
  final int start;
  final int end;
  final String text;
  final bool hasNativePosition;

  String? get cfi => hasNativePosition
      ? PdfLocator.encodeSelectionAnchor(
          startPage: pageNumber,
          startOffset: start,
          endOffset: end,
        )
      : null;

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
    this.loadOcrPage,
  });

  final PdfAnnotationManager annotationManager;
  final PdfDocument? Function() getDocument;
  final int Function() getCurrentPage;
  final Future<void> Function(int pageNumber) onGoToPage;
  final Future<void> Function(int pageNumber, PdfRect rect) onEnsureRectVisible;
  final Future<OcrPage?> Function(int pageNumber)? loadOcrPage;

  static const int _maxConsecutiveEmptyPages = 20;

  int _generation = 0;
  int? _narrationPageTransition;
  int _pageNumber = 1;
  List<PdfSentenceSpan> _sentences = const [];
  int _sentenceIndex = -1;

  Future<String> init({String? fromLocation}) async {
    final generation = ++_generation;
    _narrationPageTransition = null;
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

    // OCR has no native character rectangles to bring a skipped page into
    // view. Move only when playback starts, never while prefetching.
    if (_pageNumber != getCurrentPage()) {
      await _goToNarrationPage(_pageNumber);
      if (generation != _generation) return '';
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
    _narrationPageTransition = null;
    _sentences = const [];
    _sentenceIndex = -1;
    annotationManager.setTtsHighlight(null);
  }

  /// Called for viewport changes that did not originate from TTS navigation.
  /// A reader page turn invalidates asynchronous preparation and the old
  /// sentence cursor so late work cannot restore a highlight on the old page.
  bool onReaderPageChanged(int pageNumber, {int? actualPageNumber}) {
    // pdfrx queues onPageChanged with Future.microtask after it commits the
    // controller page. An older queued callback can arrive after a later
    // manual navigation; never treat that callback as the current viewport.
    if (actualPageNumber != null && actualPageNumber != pageNumber) {
      if (_narrationPageTransition == pageNumber) {
        _narrationPageTransition = null;
      }
      return false;
    }
    if (_narrationPageTransition == pageNumber) {
      _narrationPageTransition = null;
      return false;
    }
    // A different committed page superseded a pending TTS destination.
    _narrationPageTransition = null;
    _generation++;
    _sentences = const [];
    _sentenceIndex = -1;
    _pageNumber = pageNumber;
    annotationManager.setTtsHighlight(null);
    return true;
  }

  Future<String> prepare() async {
    var generation = _generation;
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
    if (generation != _generation) return '';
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
    await _goToNarrationPage(_pageNumber);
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
    await _goToNarrationPage(_pageNumber);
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
    await _goToNarrationPage(_pageNumber);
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
    await _goToNarrationPage(_pageNumber);
    if (generation != _generation) return '';
    return _syncHighlightAndViewport();
  }

  Future<List<TtsSentence>> collectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) async {
    var generation = _generation;
    final doc = getDocument();
    if (doc == null || doc.pages.isEmpty) return const [];
    if (_sentences.isEmpty || _sentenceIndex < 0) {
      await init();
      if (_sentences.isEmpty) return const [];
      generation = _generation;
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
      final spansForPage = await _loadPageSentences(page);
      if (generation != _generation) return const [];
      spans = spansForPage;
      if (spans.isEmpty) {
        emptySkipped++;
      } else {
        emptySkipped = 0;
      }
      startIdx = 0;
    }

    return result;
  }

  Future<void> _goToNarrationPage(int pageNumber) async {
    final currentPage = getCurrentPage();
    _narrationPageTransition = pageNumber == currentPage ? null : pageNumber;
    try {
      await onGoToPage(pageNumber);
    } catch (_) {
      if (_narrationPageTransition == pageNumber) {
        _narrationPageTransition = null;
      }
      rethrow;
    }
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
      await _goToNarrationPage(anchor.startPage);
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
      final spans = await _loadPageSentences(page);
      if (generation != _generation) return false;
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
      final spans = await _loadPageSentences(page);
      if (generation != _generation) return false;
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
      final spans = await _loadPageSentences(page);
      if (spans.isNotEmpty) return spans;
      emptyCount++;
      page++;
    }
    return const <PdfSentenceSpan>[];
  }

  Future<List<PdfSentenceSpan>> _loadPageSentences(int page) async {
    OcrPage? ocrPage;
    try {
      ocrPage = await loadOcrPage?.call(page);
    } catch (_) {
      // Damaged OCR cache must not prevent reading the native text layer.
    }
    final fullOcr = ocrPage != null && !ocrPage.partial
        ? ocrPage.lines.map((line) => line.text).join('\n')
        : '';
    final hasOcr = fullOcr.trim().isNotEmpty;
    if (!hasOcr || ocrPage?.corrected != true) {
      final nativePage = await annotationManager.loadPageStructuredText(page);
      if (nativePage != null && nativePage.fullText.trim().isNotEmpty) {
        return splitStructuredTextIntoSentences(page, nativePage.fullText);
      }
    }
    if (hasOcr) {
      return splitStructuredTextIntoSentences(page, fullOcr,
          hasNativePosition: false);
    }
    return const <PdfSentenceSpan>[];
  }

  Future<String> _syncHighlightAndViewport() async {
    final generation = _generation;
    if (_sentenceIndex < 0 || _sentenceIndex >= _sentences.length) return '';
    final current = _sentences[_sentenceIndex];
    if (!current.hasNativePosition) {
      annotationManager.setTtsHighlight(null);
      return current.text;
    }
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
    String fullText, {
    bool hasNativePosition = true,
  }) {
    if (fullText.trim().isEmpty) return const <PdfSentenceSpan>[];

    final spans = <PdfSentenceSpan>[];
    // A single newline in PDF structured text usually separates visual lines.
    // Join those into one request; blank lines retain paragraph boundaries.
    final boundaryRe = RegExp(r'[。！？!?]+|(?<=\.)\s+|\n\s*\n+');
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
          hasNativePosition: hasNativePosition,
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
