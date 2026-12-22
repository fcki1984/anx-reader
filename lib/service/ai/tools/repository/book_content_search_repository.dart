import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/ai/tools/input/book_content_search_input.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/pdf/pdf_background_search_service.dart';
import 'package:anx_reader/utils/epub_js.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/webView/gererate_url.dart';
import 'package:anx_reader/utils/webView/anx_headless_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class BookContentSearchRepository {
  BookContentSearchRepository({
    required this.ref,
    this.sources,
    this.readerQuery,
    this.requireIndexed = false,
    BooksRepository? booksRepository,
    Duration? searchTimeout,
    Duration? sessionIdleTimeout,
  })  : _booksRepository = booksRepository ?? const BooksRepository(),
        _searchTimeout = searchTimeout ?? const Duration(seconds: 15),
        _sessionIdleTimeout = sessionIdleTimeout ?? const Duration(minutes: 3);

  final WidgetRef ref;
  final ChatBookSources? sources;
  final String? readerQuery;
  // A delegate can only return numbered, independently verifiable evidence.
  // Reader fallback produces raw, unnumbered excerpts and can change UI state.
  final bool requireIndexed;
  final BooksRepository _booksRepository;
  final Duration _searchTimeout;
  final Duration _sessionIdleTimeout;

  final Map<int, _HeadlessSearchSession> _sessions = {};

  Map<String, dynamic> _indexedMatch(
      Book book, BookPassage hit, String keyword, bool semantic, int? budget,
      {required String indexKey, bool fromEnd = false}) {
    final length = (budget ?? hit.text.length).clamp(1, hit.text.length);
    final offset =
        semantic ? 0 : hit.text.toLowerCase().indexOf(keyword.toLowerCase());
    var start = fromEnd
        ? hit.text.length - length
        : (offset - length ~/ 3).clamp(0, hit.text.length - length);
    var end = start + length;
    // Keep citation offsets in UTF-16, but never cut a surrogate pair.
    bool splitsPair(int at) =>
        at > 0 &&
        at < hit.text.length &&
        (hit.text.codeUnitAt(at) & 0xfc00) == 0xdc00;
    if (splitsPair(start)) start++;
    if (splitsPair(end)) end--;
    final number = sources?.add(book.id, hit, start, end,
        indexKey: indexKey, title: book.title);
    final excerpt = hit.text.substring(start, end);
    // Numbered citations keep their full locator and offsets in ChatBookSources.
    // Avoid sending two copies of a potentially long EPUB CFI to the model.
    if (number != null) {
      return {
        'source': number,
        'chapterTitle': hit.chapter,
        'matches': [
          {'match': excerpt}
        ],
      };
    }
    return _SearchResult(
        chapterTitle: hit.chapter,
        chapterCfi: hit.locator,
        matches: [
          _SearchMatch(cfi: hit.locator, pre: '', match: excerpt, post: '')
        ]).toMap();
  }

  Future<Map<String, dynamic>> search(
    BookContentSearchInput input, {
    PdfSearchCancelToken? cancelToken,
  }) async {
    final keyword = input.keyword.trim();
    if (keyword.isEmpty) {
      throw ArgumentError('keyword must not be empty');
    }

    final book = await _resolveBook(input.bookId);
    if (BookIndex.supports(book) && cancelToken?.isCancelled != true) {
      final timer = Stopwatch()..start();
      final semantic = input.mode == 'semantic';
      try {
        final limit = input.resolvedMaxResults();
        final result = input.mode == 'auto'
            ? await ReaderMatches.forChat(book, keyword, limit: limit)
                .timeout(_searchTimeout)
            : (
                matches: await ReaderMatches.find(
                        book,
                        keyword,
                        semantic
                            ? ReaderSearchMode.semantic
                            : ReaderSearchMode.keyword,
                        question: input.includeContext ? readerQuery : null,
                        limit: limit)
                    .timeout(_searchTimeout),
                mode: semantic ? 'semantic' : 'keyword'
              );
        final found = result.matches;
        List<PassageContext>? context;
        if (input.includeContext && found.passages.isNotEmpty) {
          try {
            context = await found.context().timeout(const Duration(seconds: 2));
          } catch (_) {
            // A stale or busy index must not discard the primary results.
          }
        }
        if (cancelToken?.isCancelled == true) throw StateError('Cancelled');
        final limited = found.hasMore ||
            (result.mode != 'keyword' && found.passages.length == limit);
        final link = found.nameMatch;
        final results = [
          for (final (i, hit) in found.passages.indexed)
            _indexedMatch(book, hit, i == 1 && link != null ? link : keyword,
                semantic, input.resolvedMaxCharacters(),
                indexKey: found.key),
        ];
        final adjacent = [
          for (final entry in context ?? const <PassageContext>[])
            {
              'resultNumber': entry.result,
              if (results[entry.result - 1]['source'] case final int source)
                'adjacentToSource': source,
              'position': entry.before ? 'before' : 'after',
              ..._indexedMatch(book, entry.passage, '', true,
                  input.resolvedMaxCharacters(max: 300) ?? 300,
                  indexKey: found.key, fromEnd: entry.before),
            }
        ];
        // With many mentions of one name, the related passages can be
        // separated by several unrelated chapters in the serialized response.
        // Keep each numbered pair together; do not duplicate any book text.
        final groupContext = results.length > 1 &&
            input.mode == 'keyword' &&
            found.hasMore &&
            adjacent.isNotEmpty &&
            readerQuery != null &&
            adjacent.every(
                (e) => e['source'] != null && e['adjacentToSource'] != null);
        if (groupContext) {
          for (final entry in adjacent) {
            final hit = results[(entry['resultNumber'] as int) - 1];
            hit[entry['position'] as String] = {
              'source': entry['source'],
              'matches': entry['matches'],
            };
          }
        }
        // Only refer to excerpts actually returned in this call. Source numbers
        // belong to the whole turn, including earlier tool invocations.
        final firstSource = results.firstOrNull?['source'] as int?;
        final adjacentSource = adjacent.firstOrNull?['source'] as int?;
        return {
          'bookId': book.id,
          'bookTitle': book.title,
          'keyword': keyword,
          'mode': result.mode,
          'searchDurationMs': timer.elapsedMilliseconds,
          'completed': !limited,
          'status': limited ? 'result_limit_reached' : 'completed',
          if (link != null && firstSource != null)
            'nameCheck': {
              'spelling': link,
              if (results.length > 1 && results[1]['source'] != null)
                'exactNameSource': results[1]['source'],
              'sameChapterNeighborSource': firstSource,
              'hint': results.length > 1
                  ? 'Check whether the neighboring passage refers to this person. Different spellings may refer to other people.'
                  : 'Identity omitted by result limit. Check the exact name in keyword mode with includeContext=true.',
            },
          'results': results,
          if (results.isEmpty && input.mode == 'keyword')
            'hint':
                'No literal match. If useful, retry once with mode=auto and the original question, or use the known spelling in the book. Never guess a translation or cite an empty result.',
          if (results.isEmpty && input.mode != 'keyword')
            'hint': 'No matches. Check spelling before citing.',
          if (firstSource != null &&
              adjacentSource != null &&
              adjacent.first['adjacentToSource'] == firstSource &&
              adjacent
                      .where((c) => c['adjacentToSource'] == firstSource)
                      .length ==
                  1)
            'hint': results.length == 1
                ? 'Verify the link in context. If your answer uses both excerpts, cite [$firstSource][$adjacentSource] together.'
                : 'Read [$firstSource] and its neighbor [$adjacentSource] together first. Check if a name and a role or pronoun refer to the same person. If so, cite both [$firstSource][$adjacentSource].',
          if (input.includeContext && results.isNotEmpty && context == null)
            'contextUnavailable': true,
          if (input.includeContext && !groupContext) 'context': adjacent,
        };
      } catch (e) {
        if (requireIndexed || cancelToken?.isCancelled == true) rethrow;
        if (semantic) {
          return {
            'bookId': book.id,
            'mode': 'semantic',
            'completed': false,
            'status': 'semantic_unavailable',
            'results': [],
            'hint': 'Retry in keyword mode with a name or short literal phrase.'
          };
        }
        AnxLog.info(
            'Book index unavailable; using reader search (${e.runtimeType})');
      }
    }

    if (requireIndexed) throw StateError('Indexed evidence unavailable');
    final fallback = await _readerSearch(book, keyword, input, cancelToken);
    return {
      ...fallback,
      'mode': 'keyword',
      if (input.includeContext) 'contextUnavailable': true,
    };
  }

  Future<Map<String, dynamic>> _readerSearch(Book book, String keyword,
      BookContentSearchInput input, PdfSearchCancelToken? cancelToken) async {
    if (book.isPdf) {
      return PdfBackgroundSearchService.search(
        book: book,
        keyword: keyword,
        maxResults: input.resolvedMaxResults(),
        maxSnippets: input.resolvedMaxSnippets(),
        maxCharacters: input.resolvedMaxCharacters(),
        timeout: _searchTimeout,
        cancelToken: cancelToken,
      );
    }

    if (Platform.isWindows) {
      final playerState = epubPlayerKey.currentState;
      final currentBookId = ref.read(currentReadingProvider).book?.id;
      if (playerState != null && currentBookId == book.id) {
        AnxLog.info('BookContentSearchRepository: using live reader search '
            '(Windows, book=${book.id} is currently open)');
        return _runLiveReaderSearch(
          playerState: playerState,
          book: book,
          keyword: keyword,
          maxResults: input.resolvedMaxResults(),
          maxSnippets: input.resolvedMaxSnippets(),
          maxCharacters: input.resolvedMaxCharacters(),
        );
      }
      throw StateError(
        'book_content_search is unavailable on Windows for books that are not '
        'currently open in the reader (native WebView2 limitation). '
        'Open book id=${book.id} ("${book.title}") and retry.',
      );
    }

    final session = await _getOrCreateSession(book);

    try {
      final response = await session
          .runSearch(
            keyword: keyword,
            maxResults: input.resolvedMaxResults(),
            maxSnippets: input.resolvedMaxSnippets(),
            maxCharacters: input.resolvedMaxCharacters(),
            timeout: _searchTimeout,
          )
          .timeout(
            _searchTimeout,
            onTimeout: () => throw TimeoutException(
              'Search timed out after ${_searchTimeout.inSeconds} seconds',
            ),
          );

      return {
        'bookId': book.id,
        'bookTitle': book.title,
        'keyword': keyword,
        'results': response.results.map((result) => result.toMap()).toList(),
        'searchDurationMs': response.duration.inMilliseconds,
        'completed': response.completed,
      };
    } on Object catch (error) {
      AnxLog.severe(
          'BookContentSearchRepository: Search failed (${error.runtimeType})');
      rethrow;
    } finally {
      if (session.isActive) {
        session.scheduleDispose(_sessionIdleTimeout);
      } else {
        _sessions.remove(book.id);
      }
    }
  }

  Future<Map<String, dynamic>> _runLiveReaderSearch({
    required EpubPlayerState playerState,
    required Book book,
    required String keyword,
    required int maxResults,
    required int maxSnippets,
    required int? maxCharacters,
  }) async {
    final stopwatch = Stopwatch()..start();
    try {
      await playerState.runAiBookSearch(keyword);
      final completed =
          await _waitForTocSearchComplete(timeout: _searchTimeout);
      stopwatch.stop();

      final results = ref.read(tocSearchProvider).results;
      final mapped = results
          .take(maxResults)
          .map((result) => _SearchResult(
                chapterTitle: result.label,
                chapterCfi: result.cfi,
                matches: result.subitems
                    .take(maxSnippets)
                    .map((sub) => _SearchMatch(
                          cfi: sub.cfi,
                          pre: _SearchMatch._sanitizeSnippet(
                              sub.pre, maxCharacters),
                          match: _SearchMatch._sanitizeSnippet(
                              sub.match, maxCharacters),
                          post: _SearchMatch._sanitizeSnippet(
                              sub.post, maxCharacters),
                        ))
                    .toList(),
              ))
          .toList();

      return {
        'bookId': book.id,
        'bookTitle': book.title,
        'keyword': keyword,
        'results': mapped.map((result) => result.toMap()).toList(),
        'searchDurationMs': stopwatch.elapsed.inMilliseconds,
        'completed': completed,
      };
    } finally {
      playerState.clearSearch();
    }
  }

  Future<bool> _waitForTocSearchComplete({required Duration timeout}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (ref.read(tocSearchProvider).progress >= 1.0) {
        return true;
      }
      await Future.delayed(const Duration(milliseconds: 50));
    }
    return false;
  }

  Future<Book> _resolveBook(int bookId) async {
    if (bookId <= 0) {
      throw ArgumentError('bookId must be greater than zero');
    }

    final books = await _booksRepository.fetchByIds([bookId]);
    final book = books[bookId];
    if (book == null) {
      throw StateError('Book with id=$bookId not found.');
    }
    if (book.isDeleted) {
      throw StateError('Book with id=$bookId has been deleted.');
    }
    return book;
  }

  Future<_HeadlessSearchSession> _getOrCreateSession(Book book) async {
    final existing = _sessions[book.id];
    if (existing != null && existing.isActive) {
      existing.cancelDisposalTimer();
      return existing;
    }

    final session = _HeadlessSearchSession(
      book: book,
      idleCallback: () {
        _sessions.remove(book.id);
      },
    );

    _sessions[book.id] = session;
    await session.ensureInitialized();
    return session;
  }
}

class _HeadlessSearchSession {
  _HeadlessSearchSession({
    required this.book,
    required this.idleCallback,
  });

  final Book book;
  final VoidCallback idleCallback;

  AnxHeadlessWebView? _webView;
  EpubWebViewController? _controller;
  RegisteredBookHandle? _registeredBookHandle;
  final _AsyncLock _lock = _AsyncLock();
  Completer<void>? _readyCompleter;
  _ActiveSearch? _activeSearch;
  Timer? _disposeTimer;

  bool get isActive => _webView != null;

  Future<void> ensureInitialized() async {
    if (Platform.isWindows && webViewEnvironment == null) {
      throw StateError(
        'WebViewEnvironment is not initialized. '
        'WebView2 Runtime may not be installed.',
      );
    }

    final ready = _readyCompleter;
    if (_webView != null &&
        _controller != null &&
        ready != null &&
        ready.isCompleted) {
      return;
    }

    final url = _buildBookUrl();

    final loadCompleter = Completer<void>();
    _readyCompleter = Completer<void>();

    final headless = AnxHeadlessWebView(
      webViewEnvironment: webViewEnvironment,
      initialUrl: url,
      initialSettings: InAppWebViewSettings(
        supportZoom: false,
        isInspectable: kDebugMode,
      ),
      onWebViewCreated: (controller) {
        _controller = controller;
        controller.addJavaScriptHandler(
          handlerName: 'onSearch',
          callback: (args) {
            if (args.isEmpty) {
              return null;
            }
            final data = args.first;
            if (data is Map<String, dynamic>) {
              _handleSearchEvent(data);
            } else if (data is Map) {
              _handleSearchEvent(Map<String, dynamic>.from(data));
            }
            return null;
          },
        );
        controller.addJavaScriptHandler(
          handlerName: 'onLoadEnd',
          callback: (args) {
            final ready = _readyCompleter;
            if (ready != null && !ready.isCompleted) {
              ready.complete();
            }
            return null;
          },
        );
      },
      onLoadStop: (controller, url) {
        if (!loadCompleter.isCompleted) {
          loadCompleter.complete();
        }
      },
      onConsoleMessage: (controller, message, {required isError}) {
        AnxLog.info('Headless search webview: $message');
        if (isError) {
          AnxLog.severe('Headless search webview error: $message');
        }
      },
      onLoadError: (controller, url, code, message) {
        if (!loadCompleter.isCompleted) {
          loadCompleter.completeError(
            Exception('Failed to load reader: [$code] $message'),
          );
        }
      },
      onLoadHttpError: (controller, url, statusCode, description) {
        if (!loadCompleter.isCompleted) {
          loadCompleter.completeError(
            Exception(
                'HTTP error while loading reader: [$statusCode] $description'),
          );
        }
      },
    );

    _webView = headless;
    await headless.run();
    await loadCompleter.future.timeout(const Duration(seconds: 15),
        onTimeout: () async {
      await headless.dispose();
      _webView = null;
      _controller = null;
      throw TimeoutException('Timed out loading reader for book ${book.id}');
    });

    final readyCompleter = _readyCompleter;
    if (readyCompleter != null && !readyCompleter.isCompleted) {
      await readyCompleter.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () async {
          await headless.dispose();
          _webView = null;
          _controller = null;
          throw TimeoutException(
            'Timed out waiting for reader initialization for book ${book.id}',
          );
        },
      );
    }
  }

  Future<_SearchResponse> runSearch({
    required String keyword,
    required int maxResults,
    required int maxSnippets,
    required int? maxCharacters,
    required Duration timeout,
  }) {
    return _lock.synchronized(() async {
      cancelDisposalTimer();
      await ensureInitialized();
      await _waitUntilReady();
      final controller = _controller;
      if (controller == null) {
        throw StateError('WebView controller is not initialized');
      }

      final trimmedKeyword = keyword.trim();
      if (trimmedKeyword.isEmpty) {
        throw ArgumentError('keyword must not be empty');
      }

      final search = _ActiveSearch(
        maxResults: maxResults,
        maxSnippets: maxSnippets,
        maxCharacters: maxCharacters,
      );
      _activeSearch = search;

      final stopwatch = Stopwatch()..start();
      search.stopwatch = stopwatch;

      try {
        await controller.execute('clearSearch()');
        await controller.execute(epubSearchCommand(trimmedKeyword));
      } on Object {
        _activeSearch = null;
        rethrow;
      }

      try {
        final response =
            await search.completer.future.timeout(timeout, onTimeout: () {
          if (!search.completer.isCompleted) {
            search.completer.completeError(TimeoutException(
                'Search handler timeout after ${timeout.inSeconds} seconds'));
          }
          return search.completer.future;
        });
        stopwatch.stop();
        return response.copyWith(duration: stopwatch.elapsed);
      } finally {
        await controller.execute('clearSearch()');
        _activeSearch = null;
      }
    });
  }

  void scheduleDispose(Duration duration) {
    cancelDisposalTimer();
    _disposeTimer = Timer(duration, () async {
      await dispose();
      idleCallback();
    });
  }

  void cancelDisposalTimer() {
    _disposeTimer?.cancel();
    _disposeTimer = null;
  }

  Future<void> dispose() async {
    cancelDisposalTimer();
    Server().unregisterBookHandle(_registeredBookHandle?.handle);
    _registeredBookHandle = null;
    final webView = _webView;
    _webView = null;
    _controller = null;
    _readyCompleter = null;
    if (webView != null) {
      try {
        await webView.dispose();
      } catch (error, stackTrace) {
        AnxLog.warning(
            'HeadlessSearchSession(${book.id}): Failed to dispose webview: $error\n$stackTrace');
      }
    }
  }

  void _handleSearchEvent(Map<String, dynamic> data) {
    final active = _activeSearch;
    if (active == null) {
      return;
    }

    if (data.containsKey('process')) {
      final progress = _toDouble(data['process']);
      if (progress >= 1.0 && !active.completer.isCompleted) {
        active.complete(completed: true);
      }
      return;
    }

    if (active.results.length >= active.maxResults) {
      return;
    }

    try {
      final result = _SearchResult.fromJson(
        Map<String, dynamic>.from(data),
        maxSnippets: active.maxSnippets,
        maxCharacters: active.maxCharacters,
      );
      active.results.add(result);
      if (active.results.length >= active.maxResults) {
        active.complete(completed: true);
      }
    } on Object catch (error, stackTrace) {
      if (!active.completer.isCompleted) {
        active.completer.completeError(error, stackTrace);
      }
    }
  }

  double _toDouble(dynamic value) {
    if (value is num) {
      return value.toDouble();
    }
    if (value is String) {
      return double.tryParse(value) ?? 0;
    }
    return 0;
  }

  Future<void> _waitUntilReady() async {
    final completer = _readyCompleter;
    if (completer == null) {
      throw StateError('Reader not initialized');
    }
    if (completer.isCompleted) {
      return;
    }
    await completer.future;
  }

  String _buildBookUrl() {
    _registeredBookHandle ??= Server().registerBookFile(book.fileFullPath);
    final url = _registeredBookHandle!.url;
    final initialCfi = book.lastReadPosition;
    return generateUrl(
      url,
      initialCfi,
      importing: false,
    );
  }
}

class _ActiveSearch {
  _ActiveSearch({
    required this.maxResults,
    required this.maxSnippets,
    required this.maxCharacters,
  });

  final int maxResults;
  final int maxSnippets;
  final int? maxCharacters;
  final List<_SearchResult> results = [];
  final Completer<_SearchResponse> completer = Completer<_SearchResponse>();
  late Stopwatch stopwatch;

  void complete({required bool completed}) {
    if (completer.isCompleted) {
      return;
    }
    stopwatch.stop();
    completer.complete(_SearchResponse(
      results: List<_SearchResult>.from(results),
      completed: completed,
      duration: stopwatch.elapsed,
    ));
  }
}

class _SearchResult {
  _SearchResult({
    required this.chapterTitle,
    required this.chapterCfi,
    required this.matches,
  });

  final String chapterTitle;
  final String chapterCfi;
  final List<_SearchMatch> matches;

  Map<String, dynamic> toMap() {
    return {
      'chapterTitle': chapterTitle,
      'chapterCfi': chapterCfi,
      'matches': matches.map((match) => match.toMap()).toList(),
    };
  }

  static _SearchResult fromJson(
    Map<String, dynamic> json, {
    required int maxSnippets,
    required int? maxCharacters,
  }) {
    final label = (json['label'] as String?)?.trim() ?? '';
    final cfi = (json['cfi'] as String?)?.trim() ?? '';
    final rawSubitems = (json['subitems'] as List?) ?? const [];

    final matches = <_SearchMatch>[];
    for (final entry in rawSubitems.take(maxSnippets)) {
      if (entry is Map<String, dynamic>) {
        matches.add(_SearchMatch.fromJson(entry, maxCharacters: maxCharacters));
      } else if (entry is Map) {
        matches.add(
          _SearchMatch.fromJson(
            Map<String, dynamic>.from(entry),
            maxCharacters: maxCharacters,
          ),
        );
      }
    }

    return _SearchResult(
      chapterTitle: label,
      chapterCfi: cfi,
      matches: matches,
    );
  }
}

class _SearchMatch {
  _SearchMatch({
    required this.cfi,
    required this.pre,
    required this.match,
    required this.post,
  });

  final String cfi;
  final String pre;
  final String match;
  final String post;

  Map<String, dynamic> toMap() {
    return {
      'cfi': cfi,
      'pre': pre,
      'match': match,
      'post': post,
    };
  }

  static _SearchMatch fromJson(
    Map<String, dynamic> json, {
    required int? maxCharacters,
  }) {
    final cfi = (json['cfi'] as String?)?.trim() ?? '';
    final excerpt = (json['excerpt'] as Map?) ?? const {};
    final pre = _sanitizeSnippet(excerpt['pre'], maxCharacters);
    final match = _sanitizeSnippet(excerpt['match'], maxCharacters);
    final post = _sanitizeSnippet(excerpt['post'], maxCharacters);

    return _SearchMatch(
      cfi: cfi,
      pre: pre,
      match: match,
      post: post,
    );
  }

  static String _sanitizeSnippet(dynamic value, int? maxCharacters) {
    final content = (value is String ? value : value?.toString() ?? '').trim();
    if (maxCharacters == null || content.length <= maxCharacters) {
      return content;
    }
    return content.substring(0, maxCharacters);
  }
}

class _SearchResponse {
  const _SearchResponse({
    required this.results,
    required this.completed,
    required this.duration,
  });

  final List<_SearchResult> results;
  final bool completed;
  final Duration duration;

  _SearchResponse copyWith({
    List<_SearchResult>? results,
    bool? completed,
    Duration? duration,
  }) {
    return _SearchResponse(
      results: results ?? this.results,
      completed: completed ?? this.completed,
      duration: duration ?? this.duration,
    );
  }
}

class _AsyncLock {
  Future<void> _pending = Future.value();

  Future<T> synchronized<T>(Future<T> Function() action) {
    final completer = Completer<void>();
    final previous = _pending;
    _pending = completer.future;
    return previous.then((_) => action()).whenComplete(() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
  }
}
