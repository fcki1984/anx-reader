import 'dart:async';
import 'dart:math' as math;

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:pdfrx/pdfrx.dart';

/// Cooperative cancellation token for [PdfBackgroundSearchService].
class PdfSearchCancelToken {
  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    _isCancelled = true;
  }
}

/// Explicit terminal states for background PDF search so both UI and AI tools
/// can distinguish every failure/truncation mode cleanly.
enum PdfBackgroundSearchStatus {
  completed('completed'),
  noMatches('no_matches'),
  noTextLayer('no_text_layer'),
  resultLimitReached('result_limit_reached'),
  timeout('timeout'),
  cancelled('cancelled'),
  passwordRequired('password_required'),
  error('error');

  const PdfBackgroundSearchStatus(this.wireName);

  final String wireName;
}

/// Background full-text search for PDF books powered directly by `pdfrx`
/// (PDFium), bypassing Headless WebView and Windows WebView2 restrictions.
class PdfBackgroundSearchService {
  const PdfBackgroundSearchService._();

  static const int _contextRadius = 60;

  static Future<Map<String, dynamic>> search({
    required Book book,
    required String keyword,
    required int maxResults,
    required int maxSnippets,
    required int? maxCharacters,
    required Duration timeout,
    PdfSearchCancelToken? cancelToken,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) {
      throw ArgumentError('keyword must not be empty');
    }

    final stopwatch = Stopwatch()..start();

    await pdfrxFlutterInitialize();

    final PdfDocument document;
    try {
      // No viewer drives progressive loading for a background document.
      document = await PdfDocument.openFile(book.fileFullPath);
    } on PdfPasswordException {
      stopwatch.stop();
      return {
        'bookId': book.id,
        'bookTitle': book.title,
        'keyword': query,
        'results': const <Map<String, dynamic>>[],
        'searchDurationMs': stopwatch.elapsedMilliseconds,
        'firstMatchDurationMs': null,
        'scannedPages': 0,
        'totalPages': 0,
        'completed': false,
        'status': PdfBackgroundSearchStatus.passwordRequired.wireName,
        'error': 'Password required to search this encrypted PDF.',
      };
    } catch (e) {
      stopwatch.stop();
      return {
        'bookId': book.id,
        'bookTitle': book.title,
        'keyword': query,
        'results': const <Map<String, dynamic>>[],
        'searchDurationMs': stopwatch.elapsedMilliseconds,
        'firstMatchDurationMs': null,
        'scannedPages': 0,
        'totalPages': 0,
        'completed': false,
        'status': PdfBackgroundSearchStatus.error.wireName,
        'error': e.toString(),
      };
    }

    try {
      // This is the fallback when the index is still being prepared. It
      // must use the same edition and layers without waiting for indexing.
      final key = await BookIndex.instance.fileKey(book);
      final store = OcrStore(key.split(':').last);
      Set<int>? available;
      return await searchPageTexts(
        bookId: book.id,
        bookTitle: book.title,
        keyword: query,
        totalPages: document.pages.length,
        loadOcrPage: (page) async {
          final pages = available ??= await store.availablePages();
          return pages.contains(page) ? store.readForReading(page) : null;
        },
        loadPageText: (pageIndex) async {
          final page = document.pages[pageIndex];
          final pageText = await page.loadStructuredText(ensureLoaded: true);
          return pageText.fullText;
        },
        maxResults: maxResults,
        maxSnippets: maxSnippets,
        maxCharacters: maxCharacters,
        timeout: timeout,
        cancelToken: cancelToken,
        stopwatch: stopwatch,
      );
    } finally {
      await document.dispose();
    }
  }

  /// Pure-Dart page-scanning core separated from `PdfDocument` I/O so search
  /// status transitions, truncation limits, timeout, cancellation, and
  /// no-text-layer detection can be exhaustively unit-tested.
  static Future<Map<String, dynamic>> searchPageTexts({
    required int bookId,
    required String bookTitle,
    required String keyword,
    required int totalPages,
    required Future<String> Function(int pageIndex) loadPageText,
    Future<OcrPage?> Function(int pageNumber)? loadOcrPage,
    required int maxResults,
    required int maxSnippets,
    required int? maxCharacters,
    required Duration timeout,
    PdfSearchCancelToken? cancelToken,
    Stopwatch? stopwatch,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) {
      throw ArgumentError('keyword must not be empty');
    }

    final watch = stopwatch ?? (Stopwatch()..start());
    final pattern =
        RegExp(RegExp.escape(query), caseSensitive: false, unicode: true);
    final deadline = DateTime.now().add(timeout);

    final results = <Map<String, dynamic>>[];
    int scannedPages = 0;
    int pagesWithText = 0;
    final searchablePages = <int>[];
    final noTextLayerPages = <int>[];
    int? firstMatchDurationMs;

    bool hitResultLimit = false;
    bool hitTimeout = false;
    bool wasCancelled = false;
    String? errorMessage;

    try {
      for (int pageIndex = 0; pageIndex < totalPages; pageIndex++) {
        if (cancelToken?.isCancelled == true) {
          wasCancelled = true;
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          hitTimeout = true;
          break;
        }
        if (results.length >= maxResults) {
          // Stopped before scanning remaining pages due to maxResults cap.
          hitResultLimit = true;
          break;
        }

        final pageNumber = pageIndex + 1;
        final saved = await loadOcrPage?.call(pageNumber);
        final native = saved != null && saved.corrected && saved.replaces('')
            ? ''
            : await loadPageText(pageIndex);
        final replaced = saved?.replaces(native) == true;
        final layers = [
          (
            text: replaced ? saved!.text : native,
            ocr: replaced,
            partial: false
          ),
          if (saved?.crop case final crop?)
            (text: crop.text, ocr: true, partial: true),
        ];
        scannedPages++;

        if (cancelToken?.isCancelled == true) {
          wasCancelled = true;
          break;
        }

        if (layers.every((layer) => layer.text.trim().isEmpty)) {
          noTextLayerPages.add(pageNumber);
          continue;
        }
        pagesWithText++;
        searchablePages.add(pageNumber);

        final pageMatches = <Map<String, dynamic>>[];
        for (final layer in layers) {
          final fullText = layer.text;
          for (final match in pattern.allMatches(fullText)) {
            if (pageMatches.length >= maxSnippets) break;
            final idx = match.start;
            final end = match.end;
            firstMatchDurationMs ??= watch.elapsedMilliseconds;
            final preStart = math.max(0, idx - _contextRadius);
            final postEnd = math.min(fullText.length, end + _contextRadius);
            pageMatches.add({
              'cfi': layer.ocr
                  ? PdfLocator.encodeOcrAnchor(pageNumber, idx, end,
                      partial: layer.partial)
                  : PdfLocator.encodeSelectionAnchor(
                      startPage: pageNumber, startOffset: idx, endOffset: end),
              'pre':
                  _sanitize(fullText.substring(preStart, idx), maxCharacters),
              'match': _sanitize(fullText.substring(idx, end), maxCharacters),
              'post':
                  _sanitize(fullText.substring(end, postEnd), maxCharacters),
            });
          }
        }

        if (pageMatches.isNotEmpty) {
          results.add({
            'chapterTitle': 'Page $pageNumber',
            'chapterCfi': PdfLocator.encodePageCfi(pageNumber),
            'matches': pageMatches,
          });
          // If we just hit maxResults and there are still unscanned pages
          // remaining, mark truncated immediately so `completed` is false.
          if (results.length >= maxResults && pageIndex + 1 < totalPages) {
            hitResultLimit = true;
            break;
          }
        }
      }
    } catch (e) {
      errorMessage = e.toString();
    } finally {
      watch.stop();
    }

    final PdfBackgroundSearchStatus status;
    final bool completed;

    if (errorMessage != null) {
      status = PdfBackgroundSearchStatus.error;
      completed = false;
    } else if (wasCancelled) {
      status = PdfBackgroundSearchStatus.cancelled;
      completed = false;
    } else if (hitTimeout) {
      status = PdfBackgroundSearchStatus.timeout;
      completed = false;
    } else if (hitResultLimit) {
      status = PdfBackgroundSearchStatus.resultLimitReached;
      completed = false;
    } else if (results.isNotEmpty) {
      status = PdfBackgroundSearchStatus.completed;
      completed = true;
    } else if (totalPages > 0 && pagesWithText == 0) {
      status = PdfBackgroundSearchStatus.noTextLayer;
      completed = true;
    } else {
      status = PdfBackgroundSearchStatus.noMatches;
      completed = true;
    }

    return {
      'bookId': bookId,
      'bookTitle': bookTitle,
      'keyword': query,
      'results': results,
      'searchDurationMs': watch.elapsedMilliseconds,
      'firstMatchDurationMs': firstMatchDurationMs,
      'scannedPages': scannedPages,
      'searchablePages': searchablePages,
      'noTextLayerPages': noTextLayerPages,
      'totalPages': totalPages,
      'completed': completed,
      'status': status.wireName,
      if (errorMessage != null) 'error': errorMessage,
    };
  }

  static String _sanitize(String raw, int? maxCharacters) {
    final cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (maxCharacters == null || cleaned.length <= maxCharacters) {
      return cleaned;
    }
    return cleaned.substring(0, maxCharacters);
  }
}
