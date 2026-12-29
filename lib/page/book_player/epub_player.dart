import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/widgets/reading_page/text_replacement_page.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'dart:async';
import 'dart:convert';
import 'package:anx_reader/utils/toast/common.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/page_turn_mode.dart';
import 'package:anx_reader/enums/reading_info.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/enums/writing_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/models/reading_rules.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/image_viewer.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/book_player/local_book_chapter.dart';
import 'package:anx_reader/service/convert_to_epub/txt/txt_outline.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/utils/epub_js.dart';
import 'package:anx_reader/utils/js/epub_progress.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/epub_narration.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/coordinates_to_part.dart';
import 'package:anx_reader/utils/js/convert_dart_color_to_js.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/gererate_url.dart';
import 'package:anx_reader/utils/webView/webview_console_message.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/diagram.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/types_and_icons.dart';
import 'package:anx_reader/widgets/reading_page/epub_page_input.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';
import 'package:url_launcher/url_launcher.dart';

import 'minute_clock.dart';

class EpubPlayer extends ConsumerStatefulWidget {
  final Book book;
  final bool reference;
  final bool resumeAtCfi;
  final String? initialTargetText;
  final ValueChanged<String>? onReferenceMoved;
  final String? cfi;
  final Function showOrHideAppBarAndBottomBar;
  final Function onLoadEnd;
  final List<ReadTheme> initialThemes;
  final Function updateParent;

  const EpubPlayer(
      {super.key,
      required this.showOrHideAppBarAndBottomBar,
      required this.book,
      this.reference = false,
      this.resumeAtCfi = false,
      this.initialTargetText,
      this.onReferenceMoved,
      this.cfi,
      required this.onLoadEnd,
      required this.initialThemes,
      required this.updateParent});

  @override
  ConsumerState<EpubPlayer> createState() => EpubPlayerState();
}

enum _OpeningError { position, book }

class EpubPlayerState extends ConsumerState<EpubPlayer> {
  EpubWebViewController webViewController = const DetachedEpubController();
  late ContextMenu contextMenu;
  String cfi = '';
  double percentage = 0.0;
  String chapterTitle = '';
  String chapterHref = '';
  int chapterCurrentPage = 0;
  int chapterTotalPages = 0;
  Widget Function(Rect)? _selection;
  int selectionRevision = 0;
  bool get hasSelection => _selection != null;
  bool get ready => _pageReady;
  bool focusedReading = false;
  bool _footnoteOpen = false;

  VoidCallback? get dismissOverlay {
    if (_footnoteOpen) {
      return () => webViewController.execute('window.closeFootNote()');
    }
    return focusedReading ? toggleReadingFocus : null;
  }

  int _displayRevision = 0;
  bool _hasDisplayed = false;
  bool _rendererLost = false;
  _OpeningError? _openingError;
  // Only for this reader instance. An empty override explicitly opens page
  // one, while the saved book cursor remains untouched until a real turn.
  String? _recoveryCfi;
  late final bool _enableExercises;
  bool fixedLayout = false;
  bool chapterNavigation = false;

  void _reloadAtCurrentPosition() {
    webViewController = const DetachedEpubController();
    _pageReady = false;
    focusedReading = false;
    _footnoteOpen = false;
    _displayRevision++;
    _initialUrl = null;
    _pendingStyle.clear();
    _sentStyle.clear();
    _resetSeek();
  }

  void _onRendererLost(int revision, {_OpeningError? openingError}) {
    if (!mounted || revision != _displayRevision || _rendererLost) return;
    pageInput.cancel();
    _narration?.clear();
    setState(() {
      _rendererLost = true;
      _openingError = openingError;
      _reloadAtCurrentPosition();
      _selectionClearLocked = false;
      _selection = null;
      selectionRevision++;
      _thoughtRevision++;
      showHistory = canGoBack = canGoForward = false;
    });
    // Reveal the retry button even on a cold open. Do not mark the book as
    // opened, promote a preview to progress or start indexing on failure.
    if (!widget.reference) ReaderRoute.markReady(context);
    widget.updateParent();
  }

  bool _ruleError = false;
  late List<TextReplacement> _rules = _loadRules();

  List<TextReplacement> _loadRules() {
    if (!book.filePath.toLowerCase().endsWith('.epub')) return [];
    final key = cacheBookHash(book);
    return TextReplacement.load()
        .where((r) => r.enabled && r.appliesTo(key))
        .toList();
  }

  Future<List<String>> replacementSample() async {
    final result = await webViewController.callAsyncJavaScript(
        functionBody: 'return window.cleanupSample()');
    return (result.value as List?)?.cast<String>().toList() ?? [];
  }

  Future<void> editReplacements({String? selection}) async {
    if (!mounted || !_pageReady) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => TextReplacementPage(
            bookKey: cacheBookHash(book),
            title: book.title,
            selection: selection,
            chapter: replacementSample)));
    if (mounted) readingPageKey.currentState?.refreshReplacements();
  }

  void reloadReplacements() {
    final rules = _loadRules();
    if (jsonEncode(_rules) == jsonEncode(rules)) return;
    setState(() {
      _rules = rules;
      _ruleError = false;
      _reloadAtCurrentPosition();
    });
  }

  Future<Map<int, DisplayEdit>> _displayChanges(List<String> strings,
      {bool translation = false}) async {
    try {
      return await replaceForDisplay(
          strings, _rules.where((r) => r.translation == translation).toList());
    } catch (_) {
      if (mounted && !_ruleError) {
        _ruleError = true;
        AnxToast.show(L10n.of(context).cleanupError);
      }
      return {};
    }
  }

  Future<Object?> _displayTranslation(Object? result) async {
    if (result == null || !_rules.any((r) => r.translation)) return result;
    final lines = result is List ? result.cast<String?>() : [result as String];
    final changes = await _displayChanges(
        [for (final line in lines) line ?? ''],
        translation: true);
    // Distinguish an intentional deletion from a missing provider result.
    Object? cleaned(int i, String? line) {
      final edit = changes[i];
      if (line == null || edit == null) return line;
      return edit.text.trim().isEmpty ? const {'removed': true} : edit.text;
    }

    if (result is String) return cleaned(0, result);
    return [for (final (i, line) in lines.indexed) cleaned(i, line)];
  }

  Future<void> toggleReadingFocus() async {
    if (!_pageReady || !mounted) return;
    final enable = !focusedReading;
    final l = L10n.of(context);
    final labels = jsonEncode({
      'paragraph': l.readerFocusParagraph,
      'sentence': l.readerFocusSentence,
      'next': l.readerFocusNext,
      'previous': l.readerFocusPrevious,
      'close': l.readerStopFocus,
      'help': l.readerFocusHelp,
    });
    final result = await webViewController
        .evaluate('window.setReadingFocus($enable, $labels)');
    if (!mounted) return;
    setState(() => focusedReading = result == true || result == 'true');
    widget.updateParent();
    if (enable && !focusedReading) AnxToast.show(l.readerFocusUnavailable);
  }

  void showSelection(Widget Function(Rect) builder) {
    if (!mounted) return;
    setState(() => _selection = builder);
    widget.updateParent();
  }

  bool showHistory = false;
  bool canGoBack = false;
  bool canGoForward = false;
  late Book book;
  String? backgroundColor;
  String? textColor;
  String? _initialUrl;
  double _navigationInset = 0;
  bool _reduceMotion = false;
  final _pendingStyle = <String, Object?>{};
  final _sentStyle = <String, Object?>{};
  int? _styleFrame;
  String bookmarkCfi = '';
  bool bookmarkExists = false;
  WritingModeEnum writingMode = WritingModeEnum.horizontalTb;
  String? _lastSelectionContextText;
  bool _selectionClearLocked = false;
  bool _resumeTargetAccepted = false;
  bool _checkingPassage = false;
  RegisteredBookHandle? _registeredBookHandle;

  int _directoryRevision = 0;
  bool get _directoryOpen => readingPageKey.currentState?.directoryOpen == true;

  void setDrawerOpen(bool open) {
    if (open) {
      _directoryRevision++;
      pageInput.cancel();
    }
    if (mounted && _pageReady) {
      webViewController.execute('window.setReaderDrawerOpen?.($open);');
    }
  }

  late final pageInput = EpubPageInput(
    blocked: () =>
        !mounted ||
        !_pageReady ||
        !_isTopOfNavigationStack ||
        _directoryOpen ||
        _footnoteOpen ||
        focusedReading ||
        hasSelection ||
        readingPageKey.currentState?.bottomBarOffstage == false,
    next: nextPage,
    previous: prevPage,
  );

  // to know anytime if we are on top of navigation stack
  bool get _isTopOfNavigationStack =>
      ModalRoute.of(context)?.isCurrent ?? false;

  void prevPage() {
    webViewController.execute('''
      if (typeof clearSelection === 'function') { clearSelection(); }
      prevPage();
      ''');
  }

  void nextPage() {
    webViewController.execute('''
      if (typeof clearSelection === 'function') { clearSelection(); }
      nextPage();
      ''');
  }

  List<TocItem> paneToc = const [];
  TxtOutline? txtOutline;
  StreamSubscription<TxtOutline>? _outlineChanges;
  EpubOutline? epubOutline;
  StreamSubscription<EpubOutline>? _epubChanges;
  bool get customNavigation =>
      txtOutline?.customNavigation == true ||
      epubOutline?.customNavigation == true;
  TocItem? _chapterAt(String cfi, {int offset = 0, String? preferredHref}) =>
      txtOutline?.at(cfi, offset: offset, preferredHref: preferredHref) ??
      epubOutline?.at(cfi, offset: offset, preferredHref: preferredHref);
  String _nativeTitle = '';
  String _nativeHref = '';
  String? _outlineTarget;

  void _updateChapter() {
    final current = _chapterAt(cfi, preferredHref: _outlineTarget);
    if (_outlineTarget != current?.href) _outlineTarget = null;
    chapterTitle = current?.label ?? _nativeTitle;
    chapterHref = current?.href ?? _nativeHref;
  }

  void _showOutline({TxtOutline? txt, EpubOutline? epub}) {
    if (!mounted) return;
    setState(() {
      txtOutline = txt;
      epubOutline = epub;
      _outlineTarget = null;
      paneToc = txt?.items ?? epub!.items;
      _updateChapter();
    });
    if (!widget.reference) {
      ref.read(bookTocProvider.notifier).setToc(paneToc, bookId: book.id);
      ref
          .read(currentReadingProvider.notifier)
          .update(chapterTitle: chapterTitle, chapterHref: chapterHref);
    }
    widget.updateParent();
  }

  Future<void> _receiveToc(List<TocItem> toc) async {
    if (!mounted) return;
    paneToc = toc;
    if (widget.reference) widget.updateParent();
    if (!widget.reference) {
      ref.read(bookTocProvider.notifier).setToc(paneToc, bookId: book.id);
    }
    try {
      final outline = await TxtOutline.open(book, toc);
      if (!mounted || !identical(paneToc, toc)) return;
      if (outline != null) {
        _outlineChanges ??=
            TxtOutline.changesFor(book).listen((o) => _showOutline(txt: o));
        _showOutline(txt: outline);
        return;
      }
    } catch (error) {
      AnxLog.warning('Could not read TXT chapter headings: $error');
    }
    if (!mounted ||
        !identical(paneToc, toc) ||
        !book.filePath.toLowerCase().endsWith('.epub')) return;
    _epubChanges ??=
        EpubOutline.changesFor(book).listen((o) => _showOutline(epub: o));
    var outline = EpubOutline.original(toc);
    try {
      outline = await EpubOutline.open(book, toc, webViewController);
    } catch (error) {
      AnxLog.warning('Could not restore the EPUB chapter rule: $error');
    }
    if (mounted && identical(paneToc, toc)) _showOutline(epub: outline);
  }

  bool _goToOutlineChapter(int offset) {
    if (!customNavigation) return false;
    final target =
        _chapterAt(cfi, offset: offset, preferredHref: _outlineTarget);
    if (target != null) goToHref(target.href);
    return true;
  }

  void prevChapter() {
    if (_goToOutlineChapter(-1)) return;
    webViewController.execute('''
      prevSection()
      ''');
  }

  void nextChapter() {
    if (_goToOutlineChapter(1)) return;
    webViewController.execute('''
      nextSection()
      ''');
  }

  late final EpubTranslationSession _translation;

  EpubTranslationSession get translation => _translation;
  bool _translationErrorShown = false;

  void applyTranslation({bool resetCache = false}) {
    if (!mounted) return;
    _translationErrorShown = false;
    if (_pageReady) _applyTranslationMode(resetCache: resetCache);
    widget.updateParent();
  }

  void _onTranslationSettingsChanged() {
    if (!widget.reference && _translation.refreshSettings() && _pageReady) {
      applyTranslation(resetCache: true);
    }
  }

  void _applyTranslationMode({bool resetCache = false}) {
    final mode = widget.reference ? TranslationModeEnum.off : _translation.mode;
    final l = L10n.of(context);
    final options = mode == TranslationModeEnum.parallel
        ? {
            'title': l.parallelTranslation,
            'stacked': _translation.stacked,
            'returnTap': l.parallelReturnTap,
            'loading': l.parallelLoading,
            'retry': l.parallelRetry,
            'uncached': l.parallelUncached,
            'empty': l.parallelNoText,
            'close': MaterialLocalizations.of(context).closeButtonLabel,
            'menu': l.parallelMenu,
            'cachedOnly': _translation.cachedOnly,
          }
        : null;
    webViewController.execute('''
      if (typeof reader !== 'undefined' && typeof reader.view !== 'undefined' && reader.view.setTranslationMode) {
        reader.view.setTranslationMode('${mode.code}', $resetCache, ${jsonEncode(options)});
      }
      ''');
  }

  int _seekId = 0;
  int _confirmedSeekId = 0;
  Completer<void>? _relocation;

  void _resetSeek() {
    _relocation?.complete();
    _relocation = null;
    _seekId = 0;
    _confirmedSeekId = 0;
  }

  Future<void> goToPercentage(double value) async {
    if (!_pageReady) throw StateError('Reader is not ready');
    final id = ++_seekId;
    _relocation?.complete();
    final relocated = _relocation = Completer<void>();
    final controller = webViewController;
    try {
      // The script result and the page-start location use separate channels.
      // Neither is guaranteed to reach Flutter first.
      await Future.wait<void>([
        controller
            .callAsyncJavaScript(
                functionBody: 'return await window.goToPercent($value, $id);')
            .then<void>((result) {
          if (result.value != true) throw StateError('Seek rejected');
        }),
        relocated.future,
      ], eagerError: true)
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      if (mounted && controller == webViewController && id == _seekId) rethrow;
    } finally {
      if (_relocation == relocated) {
        _relocation = null;
        relocated.complete();
      }
    }
  }

  // Moving focus to the search WebView can clear the native selection.
  // Keep the captured excerpt usable when switching back to translation.
  void setSelectionClearLocked(bool locked) => _selectionClearLocked = locked;

  void restoreReaderFocus() {
    // CEF may still hold GTK/browser focus after a page click dismissed the
    // menu; release it so arrow keys reach Flutter again.
    webViewController.setBrowserFocus(false);
    webViewController.execute(
      "try { window.__anxResetClickSuppress && window.__anxResetClickSuppress(); } catch (_) {}",
    );
    readingPageKey.currentState?.requestReaderFocus();
  }

  bool _pageReady = false;

  void refreshReadingBackground() {
    if (!mounted) return;
    final colors = Prefs().effectiveReadTheme(isDarkMode, widget.initialThemes);
    setState(() {
      textColor = colors.textColor;
      backgroundColor = colors.backgroundColor;
    });
    if (_pageReady) changeBgimgEffect();
  }

  void _queueStyle(Map<String, Object?> changes) {
    if (!mounted) return;
    _pendingStyle.addAll(changes);
    if (!_pageReady || _styleFrame != null) return;
    _styleFrame = WidgetsBinding.instance.scheduleFrameCallback((_) {
      _styleFrame = null;
      if (!mounted || !_pageReady) return;
      _pendingStyle.removeWhere((key, value) =>
          _sentStyle.containsKey(key) && _sentStyle[key] == value);
      if (_pendingStyle.isEmpty) return;
      final payload = jsonEncode(_pendingStyle);
      _sentStyle.addAll(_pendingStyle);
      _pendingStyle.clear();
      webViewController.execute('changeStyle($payload)');
    });
  }

  void changeStyle(BookStyle? bookStyle) {
    final style = bookStyle ?? Prefs().bookStyle;
    _queueStyle({
      'fontSize': style.fontSize,
      'spacing': style.lineHeight,
      'fontWeight': style.fontWeight,
      'paragraphSpacing': style.paragraphSpacing,
      'topMargin': style.topMargin,
      'bottomMargin': style.bottomMargin,
      'sideMargin': style.sideMargin,
      'letterSpacing': style.letterSpacing,
      'textIndent': style.indent,
      'maxColumnCount': style.maxColumnCount,
      'columnThreshold': style.columnThreshold,
      'writingMode': Prefs().writingMode.code,
      'textAlign': Prefs().textAlignment.code,
      ..._backgroundStyle(),
      'customCSS': Prefs().customCSS,
      'customCSSEnabled': Prefs().customCSSEnabled,
      'useBookStyles': Prefs().useBookStyles,
      'headingFontSize': style.headingFontSize,
      'codeHighlightTheme': Prefs().codeHighlightTheme.code,
    });
  }

  Map<String, Object?> _backgroundStyle() {
    final bgimg = Prefs().bgimg;
    return {
      'backgroundImage': bgimg.getEffectiveUrl(
        isDarkMode: isDarkMode,
        autoAdjust: Prefs().autoAdjustReadingTheme,
      ),
      'bgimgBlur': bgimg.blur,
      'bgimgOpacity': bgimg.opacity,
      'bgimgFit': Prefs().bgimgFit.code,
    };
  }

  void changeBgimgEffect() {
    if (!mounted) return;
    _queueStyle({
      ..._backgroundStyle(),
      'backgroundColor': '#${convertDartColorToJs(backgroundColor!)}',
      'fontColor': '#${convertDartColorToJs(textColor!)}',
    });
  }

  void changeReadingRules(ReadingRules readingRules) {
    webViewController.execute('''
      readingFeatures({
        convertChineseMode: '${readingRules.convertChineseMode.name}',
        bionicReadingMode: ${readingRules.bionicReading},
      })
    ''');
  }

  void changeFont(FontModel font) => _queueStyle({
        'fontName': font.name,
        'fontPath': font.path,
      });

  void changePageTurnStyle(PageTurn pageTurnStyle) =>
      _queueStyle({'pageTurnStyle': pageTurnStyle.name});

  void goToHref(String href) {
    if (customNavigation && href.startsWith('epubcfi(')) {
      _outlineTarget = href;
      // Foliate sends no relocation when the destination is already visible.
      if (_chapterAt(cfi, preferredHref: href)?.href == href) {
        setState(_updateChapter);
        if (!widget.reference) {
          ref
              .read(currentReadingProvider.notifier)
              .update(chapterTitle: chapterTitle, chapterHref: chapterHref);
        }
        widget.updateParent();
      }
    }
    webViewController.execute('goToHref(${jsonEncode(href)})');
  }

  void goToCfi(String cfi) =>
      webViewController.execute('goToCfi(${jsonEncode(cfi)})');

  void continueAt(String target, double fraction) {
    if (!_pageReady || widget.reference) return;
    webViewController.execute(
        'window.anxContinueAt(${jsonEncode(target)}, ${jsonEncode(fraction)})');
  }

  Future<bool> _resumeVerifiedTarget(dynamic result) async {
    if (!mounted || result is! Map || result['resolved'] != true) return false;
    final targetCfi = result['cfi'];
    final fraction = double.tryParse(result['fraction'].toString());
    if (targetCfi is! String ||
        targetCfi.isEmpty ||
        fraction == null ||
        !fraction.isFinite) return false;
    _resumeTargetAccepted = true;
    cfi = targetCfi;
    percentage = fraction.clamp(0.0, 1.0);
    await _recordPosition(cfi, percentage);
    return true;
  }

  Future<bool> goToCfiVerified(String targetCfi, String match) async {
    if (_checkingPassage) return false;
    _checkingPassage = true;
    final controller = webViewController;
    final dynamic target;
    try {
      final result = await controller.callAsyncJavaScript(
        functionBody:
            'return window.goToCfiVerified(${jsonEncode(targetCfi)}, ${jsonEncode(match)})',
      );
      target = result.value;
    } catch (_) {
      // The WebView may already have been closed while resolving a chapter.
      return false;
    } finally {
      _checkingPassage = false;
    }
    if (!mounted || controller != webViewController) return false;
    return _resumeVerifiedTarget(target);
  }

  Future<bool> showBookPassage(BookPassage passage) async {
    try {
      final result = await webViewController.callAsyncJavaScript(
        functionBody: 'return window.showBookPassage('
            '${jsonEncode(passage.locator)}, ${jsonEncode(passage.text)})',
      );
      return result.value == true || result.value == 'true';
    } catch (_) {
      return false;
    }
  }

  void addAnnotation(BookNote bookNote) {
    final payload = jsonEncode(bookNote.toJson());
    final command = 'addAnnotation($payload)';
    webViewController.execute(command);
    readingPageKey.currentState?.mirrorMark(this, command);
  }

  void addBookmark(BookmarkModel bookmark) {
    webViewController.execute(addBookmarkAnnotationCommand(
      id: bookmark.id,
      cfi: bookmark.cfi,
    ));
  }

  void addBookmarkHere() {
    webViewController.execute('''
      addBookmarkHere()
      ''');
  }

  void removeBookmarkHere() {
    if (bookmarkCfi.isEmpty) return;
    ref.read(BookmarkProvider(widget.book.id).notifier).removeBookmark(
          cfi: bookmarkCfi,
        );
  }

  void removeAnnotation(String cfi, {Object? id, String? type}) {
    final command = type == 'bookmark'
        ? removeBookmarkAnnotationCommand(cfi: cfi, id: id)
        : 'removeAnnotation(${jsonEncode(cfi)}, ${jsonEncode(id)}, ${jsonEncode(type)})';
    webViewController.execute(command);
    if (type == 'bookmark' || cfi != bookmarkCfi) {
      readingPageKey.currentState?.mirrorMark(this, command);
    }
  }

  void clearSearch() {
    ref.read(tocSearchProvider.notifier).clear();
    _clearSearchHighlights();
  }

  void search(String text) {
    final sanitized = text.trim();
    if (sanitized.isEmpty) {
      clearSearch();
      return;
    }
    unawaited(_searchBook(sanitized));
  }

  Future<void> runAiBookSearch(String keyword) => _searchBook(keyword);

  Future<void> _searchBook(String keyword) async {
    ref.read(tocSearchProvider.notifier).start(keyword);
    await webViewController.execute(epubSearchCommand(keyword));
  }

  void _clearSearchHighlights() {
    webViewController.execute("clearSearch()");
  }

  late final _narration = AnxPlatform.isAndroid
      ? EpubNarration(
          collect: (count) => _collectFromView(count, true, 1),
          highlight: _highlightInView,
        )
      : null;

  Future<String> _ttsCall(String expression) async =>
      _jsString(await webViewController.callAsyncJavaScript(
        functionBody: 'return await $expression',
      ));

  Future<String> initTts({String? fromCfi}) {
    final here = fromCfi != null && fromCfi.isNotEmpty
        ? 'ttsFromCfi(${jsonEncode(fromCfi)})'
        : 'ttsHere()';
    return _narration?.start(() => _ttsCall(here)) ?? _ttsCall(here);
  }

  void ttsStop() {
    _narration?.clear();
    webViewController.execute("ttsStop()");
  }

  Future<String> ttsNext() =>
      _narration?.step(1, () => _ttsCall('ttsNext(!document.hidden)')) ??
      _ttsCall('ttsNext()');

  Future<String> ttsPrev() =>
      _narration?.step(-1, () => _ttsCall('ttsPrev()')) ??
      _ttsCall('ttsPrev()');

  Future<String> ttsPrevSection() =>
      _narration?.start(() => _ttsCall('ttsPrevSection()')) ??
      _ttsCall('ttsPrevSection()');

  Future<String> ttsNextSection() =>
      _narration?.start(() => _ttsCall('ttsNextSection()')) ??
      _ttsCall('ttsNextSection()');

  Future<String> ttsPrepare() async =>
      (await webViewController.evaluate("ttsPrepare()"))?.toString() ?? '';

  TtsSentence? _parseTtsSentence(dynamic value) {
    if (value is Map<dynamic, dynamic>) {
      try {
        return TtsSentence.fromMap(value);
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  List<TtsSentence> _parseTtsSentences(dynamic value) {
    if (value is! List) return const [];

    final sentences = <TtsSentence>[];
    for (final item in value) {
      final sentence = _parseTtsSentence(item);
      if (sentence != null) {
        sentences.add(sentence);
      }
    }
    return sentences;
  }

  Future<TtsSentence?> ttsCurrentDetail() async {
    final result = await webViewController.callAsyncJavaScript(
      functionBody: 'return ttsCurrentDetail()',
    );
    return _parseTtsSentence(result.value);
  }

  Future<List<TtsSentence>> ttsCollectDetails({
    required int count,
    bool includeCurrent = false,
    int offset = 1,
  }) async {
    return _narration?.peek(count, includeCurrent, offset) ??
        await _collectFromView(count, includeCurrent, offset);
  }

  Future<List<TtsSentence>> _collectFromView(
      int count, bool includeCurrent, int offset) async {
    final result = await webViewController.callAsyncJavaScript(
      functionBody:
          'return ttsCollectDetails($count, ${includeCurrent ? 'true' : 'false'}, $offset)',
    );
    return _parseTtsSentences(result.value);
  }

  String _jsString(EpubJavaScriptResult result) =>
      result.value?.toString() ?? '';

  Future<void> ttsHighlightByCfi(String cfi) async {
    if (_narration?.currentCfi == cfi) return;
    await _highlightInView(cfi, true);
  }

  Future<void> _highlightInView(String cfi, bool visible) async {
    await webViewController.callAsyncJavaScript(
      functionBody: 'return ttsHighlightByCfi(${jsonEncode(cfi)}, $visible)',
    );
  }

  Future<bool> isFootNoteOpen() async =>
      (await webViewController.evaluate("window.isFootNoteOpen()")) == true;

  void backHistory() {
    webViewController.execute("back()");
  }

  void forwardHistory() {
    webViewController.execute("forward()");
  }

  void refreshToc() {
    webViewController.execute("refreshToc()");
  }

  Future<String> theChapterContent() => _getCurrentChapterContent();

  Future<String> previousContent(int count) async =>
      (await webViewController.evaluate("previousContent($count)")).toString();

  Future<String> _getCurrentChapterContent({int? maxCharacters}) =>
      _readChapter(chapterHref, maxCharacters: maxCharacters, current: true);

  Future<String> _getChapterContentByHref(String href, {int? maxCharacters}) =>
      _readChapter(href, maxCharacters: maxCharacters, current: false);

  Future<String> _readChapter(String href,
      {required bool current, int? maxCharacters}) async {
    if (!current && href.isEmpty) return '';
    final options = jsonEncode({
      'href': href,
      if (href.isNotEmpty) 'nextHref': nextChapterHref(paneToc, href),
      'maxChars': maxCharacters,
    });
    final result = await webViewController.callAsyncJavaScript(
      functionBody: current
          ? 'return await theChapterContent($options)'
          : 'return await getChapterContentByHref(${jsonEncode(href)}, $options)',
    );
    final value = result.value;
    return value is String
        ? _normalizeChapterContent(value, maxCharacters)
        : '';
  }

  String _normalizeChapterContent(String? content, int? maxCharacters) {
    if (content == null || content.isEmpty) {
      return '';
    }
    final trimmed = content.trim();
    if (maxCharacters != null &&
        maxCharacters > 0 &&
        trimmed.length > maxCharacters) {
      return trimmed.substring(0, maxCharacters);
    }
    return trimmed;
  }

  void _registerChapterContentBridge() {
    ref.read(chapterContentBridgeProvider.notifier).state =
        ChapterContentHandlers(
      fetchCurrentChapter: ({int? maxCharacters}) =>
          _getCurrentChapterContent(maxCharacters: maxCharacters),
      fetchChapterByHref: (href, {int? maxCharacters}) =>
          _getChapterContentByHref(href, maxCharacters: maxCharacters),
    );
  }

  Future<void> _handleExternalLink(dynamic rawLink) async {
    String? normalizeExternalLink(dynamic raw) {
      if (raw == null) {
        return null;
      }
      if (raw is String && raw.trim().isNotEmpty) {
        return raw.trim();
      }
      if (raw is Map && raw['href'] is String) {
        final href = raw['href'].toString().trim();
        return href.isEmpty ? null : href;
      }
      return null;
    }

    final link = normalizeExternalLink(rawLink);
    if (!mounted || link == null) {
      return;
    }

    final uri = Uri.tryParse(link);
    if (uri == null || uri.scheme.isEmpty || uri.scheme == 'javascript') {
      AnxLog.warning('Ignored invalid external link: $link');
      return;
    }

    final shouldOpen = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final l10n = L10n.of(dialogContext);
        return AlertDialog(
          title: Text(l10n.readingPageOpenExternalLinkTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.readingPageOpenExternalLinkMessage),
              const SizedBox(height: 8),
              SelectableText(link),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(l10n.readingPageOpenExternalLinkAction),
            ),
          ],
        );
      },
    );

    if (shouldOpen != true) {
      return;
    }

    final opened = await launchUrl(
      uri,
      mode: LaunchMode.externalApplication,
    );
    if (!opened) {
      AnxLog.warning('Failed to open external link: $link');
    }
  }

  void onClick(Map<String, dynamic> location) {
    if (_directoryOpen) return;
    readingPageKey.currentState?.resetAwakeTimer();
    if (hasSelection) {
      removeOverlay();
      return;
    }
    final x = location['x'];
    final y = location['y'];
    final part = coordinatesToPart(x, y);

    PageTurningType action;
    final pageTurnMode = PageTurnMode.fromCode(Prefs().pageTurnMode);

    if (pageTurnMode == PageTurnMode.simple) {
      // Use predefined page turning types
      final currentPageTurningType = Prefs().pageTurningType;
      final pageTurningType = pageTurningTypes[currentPageTurningType];
      action = pageTurningType[part];

      // Apply swap if enabled
      if (Prefs().swapPageTurnArea) {
        if (action == PageTurningType.prev) {
          action = PageTurningType.next;
        } else if (action == PageTurningType.next) {
          action = PageTurningType.prev;
        }
      }
    } else {
      // Use custom configuration
      final customConfig = Prefs().customPageTurnConfig;
      action = PageTurningType.values[customConfig[part]];
    }

    // Disable mouse/touch page turning when keyboard shortcuts are enabled
    if (Prefs().keyboardShortcutTurnPage) {
      // Only allow menu action, disable prev/next page turning
      if (action == PageTurningType.prev || action == PageTurningType.next) {
        return;
      }
    }

    switch (action) {
      case PageTurningType.prev:
        prevPage();
        break;
      case PageTurningType.next:
        nextPage();
        break;
      case PageTurningType.menu:
        widget.showOrHideAppBarAndBottomBar(true);
        break;
      case PageTurningType.none:
        break;
    }
  }

  late final StreamSubscription<int> _noteChanges;
  int _thoughtRevision = 0;
  bool _showingThoughts = false;

  Future<void> refreshThoughts() async {
    if (!mounted || !_pageReady) return;
    final revision = ++_thoughtRevision;
    final counts = <String, int>{};
    final visible = Prefs().prefs.getBool('showThoughtCounts') ?? true;
    final notes = await bookNoteDao.selectBookNotesByBookId(book.id,
        includeThoughts: true);
    if (!mounted || !_pageReady || revision != _thoughtRevision) return;
    for (final note in notes) {
      if (note.hasThought && note.cfi.isNotEmpty) {
        counts.update(note.cfi, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final label = L10n.of(context).thoughts;
    await webViewController.execute(
        'reader.view.setThoughtCounts(${jsonEncode(counts)}, ${jsonEncode(label)}, $visible)');
  }

  Future<Map?> adjustSelection(String cfi, String operation) async {
    if (!mounted || !_pageReady) return null;
    final raw = await webViewController.evaluate(
        'JSON.stringify(adjustReaderSelection(${jsonEncode(cfi)}, ${jsonEncode(operation)}))');
    final data = raw is String ? jsonDecode(raw) : raw;
    return mounted && data is Map ? data : null;
  }

  Future<void> openThoughts(String anchor, String text,
      {bool write = false, ReadingSelection? selection}) async {
    if (_showingThoughts || anchor.isEmpty || !mounted || !_pageReady) return;
    _showingThoughts = true;
    try {
      final anchors = <String>{anchor};
      try {
        final raw = await webViewController.evaluate(
            'JSON.stringify(reader.view.thoughtAnchors(${jsonEncode(anchor)}))');
        final data = raw is String ? jsonDecode(raw) : raw;
        if (data is List) anchors.addAll(data.whereType<String>());
      } catch (_) {
        // The original selection is still useful if its chapter unloaded.
      }
      if (!mounted) return;
      readingPageKey.currentState?.releaseReaderFocusForChrome();
      await showThoughts(
          context,
          book,
          AiReadingQuoteContext(
            selectedText: text,
            bookId: book.id,
            bookTitle: book.title,
            chapterTitle: chapterTitle,
            cfi: anchor,
          ),
          anchors: anchors,
          selection: selection,
          write: write,
          allowAI: true);
      if (mounted) ref.invalidate(bookNotesControllerProvider(book));
    } finally {
      _showingThoughts = false;
      if (mounted && write) webViewController.execute('clearSelection()');
    }
  }

  Future<void> renderAnnotations(EpubWebViewController controller) async {
    List<BookNote> annotationList =
        await bookNoteDao.selectBookNotesByBookId(widget.book.id);
    if (!mounted || controller != webViewController) return;
    await controller
        .execute('renderAnnotations(${jsonEncode(annotationList)})');
  }

  Future<void> setHandler(EpubWebViewController controller) async {
    void listen({
      required String handlerName,
      required EpubJavaScriptHandler callback,
    }) {
      controller.addJavaScriptHandler(
        handlerName: handlerName,
        callback: (args) {
          if (!mounted || controller != webViewController) return null;
          return callback(args);
        },
      );
    }

    listen(
        handlerName: 'onReadingFocusClosed',
        callback: (_) {
          if (!mounted || controller != webViewController) return;
          setState(() => focusedReading = false);
          widget.updateParent();
        });
    listen(
        handlerName: 'onOpeningError',
        callback: (args) {
          if (_pageReady) return;
          final error = args.firstOrNull;
          final missingPosition =
              error is Map && error['code'] == 'ANX_POSITION_UNAVAILABLE';
          _onRendererLost(_displayRevision,
              openingError: missingPosition
                  ? _OpeningError.position
                  : _OpeningError.book);
        });
    listen(
        handlerName: 'onLoadEnd',
        callback: (args) async {
          if (!mounted || controller != webViewController) return;
          if (!widget.reference) {
            await controller.execute(watchEpubProgress);
            if (!mounted || controller != webViewController) return;
          }
          final capabilities = args.isEmpty ? null : args.first;
          if (capabilities is Map) {
            fixedLayout = capabilities['fixedLayout'] == true;
            chapterNavigation = capabilities['chapterNavigation'] == true;
            // Publish readiness only after the verified handoff is persisted.
            // A style reload has no quoted text and cannot promote a preview.
            if (widget.resumeAtCfi &&
                _recoveryCfi == null &&
                !widget.reference &&
                !_hasDisplayed) {
              final target = capabilities['initialTarget'];
              if (widget.cfi == null) {
                // A comparison pane was promoted to the main reading view.
                // Keep its exact start and fraction across the new layout.
                if (target is Map && target['resolved'] == true) {
                  await _recordPosition(
                      book.lastReadPosition, book.readingPercentage);
                }
              } else {
                await _resumeVerifiedTarget(target);
              }
              if (!mounted || controller != webViewController) return;
            }
          }
          if (_enableExercises && !widget.reference) {
            // Only this primary reader has a host capable of granting access.
            // Imports, indexing and references never send this command.
            controller.execute('window.__anxEnableExercises()').ignore();
          }
          _applyTranslationMode();
          _hasDisplayed = true;
          _pageReady = true;
          if (_directoryOpen) setDrawerOpen(true);
          if (!widget.reference) {
            _recordOpen();
            _registerChapterContentBridge();
          }
          if (_pendingStyle.isNotEmpty) _queueStyle(const {});
          unawaited(refreshThoughts());
          widget.onLoadEnd();
          if (!widget.reference) widget.updateParent();
        });

    listen(
        handlerName: 'onReadingPosition',
        callback: (args) async {
          if (!mounted ||
              controller != webViewController ||
              !_pageReady ||
              args.isEmpty ||
              args.first is! Map) {
            return;
          }
          final location = args.first as Map;
          final seek = location['seekId'];
          if (seek != null && seek != _seekId) return;
          final position = location['cfi'];
          final fraction = location['percentage'];
          if (position is String && fraction is num && fraction.isFinite) {
            await _recordPosition(
                position, fraction.clamp(0.0, 1.0).toDouble());
          }
        });
    listen(
        handlerName: 'onRelocated',
        callback: (args) {
          if (!mounted || controller != webViewController) return;
          Map<String, dynamic> location = args[0];
          final incomingSeekId = (location['seekId'] as num?)?.toInt() ?? 0;
          if (_relocation != null) {
            if (incomingSeekId != _seekId) return;
          } else if (incomingSeekId < _confirmedSeekId) {
            return;
          }
          if (incomingSeekId > _confirmedSeekId) {
            _confirmedSeekId = incomingSeekId;
          }
          final nextCfi = location['cfi'] as String?;
          final value = double.tryParse(location['percentage'].toString());
          if (!mounted ||
              nextCfi == null ||
              nextCfi.isEmpty ||
              value == null ||
              !value.isFinite) {
            return;
          }
          _relocation?.complete();
          _relocation = null;
          final nextPercentage = value.clamp(0.0, 1.0);
          if (cfi == nextCfi &&
              percentage == nextPercentage &&
              chapterCurrentPage == location['chapterCurrentPage'] &&
              chapterTotalPages == location['chapterTotalPages']) {
            return;
          }
          setState(() {
            cfi = nextCfi;
            percentage = nextPercentage;
            _nativeTitle = location['chapterTitle'] ?? '';
            _nativeHref = location['chapterHref'] ?? '';
            _updateChapter();
            chapterCurrentPage = location['chapterCurrentPage'] ?? 0;
            chapterTotalPages = location['chapterTotalPages'] ?? 0;
            bookmarkExists = location['bookmark']['exists'] ?? false;
            bookmarkCfi = location['bookmark']['cfi'] ?? '';
            writingMode =
                WritingModeEnum.fromCode(location['writingMode'] ?? '');
          });
          if (widget.reference) {
            if (cfi.isNotEmpty) widget.onReferenceMoved?.call(cfi);
            widget.updateParent();
            readingPageKey.currentState?.resetAwakeTimer();
            return;
          }
          ref.read(currentReadingProvider.notifier).update(
                cfi: cfi,
                percentage: percentage,
                chapterTitle: chapterTitle,
                chapterHref: chapterHref,
                chapterCurrentPage: chapterCurrentPage,
                chapterTotalPages: chapterTotalPages,
              );
          widget.updateParent();
          if (_pageReady) _recordOpen();
          readingPageKey.currentState?.resetAwakeTimer();
        });
    listen(
        handlerName: 'onClick',
        callback: (args) {
          Map<String, dynamic> location = args[0];
          onClick(location);
        });
    listen(
      handlerName: 'onExternalLink',
      callback: (args) async {
        if (_directoryOpen) return;
        final payload = args.isNotEmpty ? args.first : null;
        await _handleExternalLink(payload);
      },
    );
    listen(
        handlerName: 'onSetToc',
        callback: (args) {
          List<dynamic> t = args[0];
          final toc = t.map((i) => TocItem.fromJson(i)).toList();
          unawaited(_receiveToc(toc));
        });
    listen(
        handlerName: 'onSelectionEnd',
        callback: (args) {
          if (_directoryOpen) return;
          removeOverlay();
          Map<String, dynamic> location = args[0];
          String cfi = location['cfi'];
          String text = location['text'];
          bool footnote = location['footnote'];
          final rawContextText = location['contextText']?.toString();
          _lastSelectionContextText =
              (rawContextText?.trim().isEmpty ?? true) ? null : rawContextText;
          double left = (location['pos']['left'] as num).toDouble();
          double top = (location['pos']['top'] as num).toDouble();
          double right = (location['pos']['right'] as num).toDouble();
          double bottom = (location['pos']['bottom'] as num).toDouble();
          showContextMenu(
            this,
            left,
            top,
            right,
            bottom,
            text,
            cfi,
            null,
            footnote,
            writingMode.isVertical ? Axis.vertical : Axis.horizontal,
            contextText: _lastSelectionContextText,
          );
        });
    listen(
        handlerName: 'onSelectionCleared',
        callback: (args) {
          if (_selectionClearLocked) return;
          _lastSelectionContextText = null;
          removeOverlay();
          restoreReaderFocus();
        });
    listen(
        handlerName: 'onAnnotationClick',
        callback: (args) {
          if (_directoryOpen) return;
          removeOverlay();
          Map<String, dynamic> annotation = args[0];

          if (annotation['annotation'] == null) {
            // Check if TTS is active and the click is on the currently read text
            final currentTtsState = TtsHandler().ttsStateNotifier.value;
            if (currentTtsState == TtsStateEnum.playing ||
                currentTtsState == TtsStateEnum.paused) {
              if (currentTtsState == TtsStateEnum.playing) {
                audioHandler.pause();
              } else {
                audioHandler.play();
              }
              return;
            }
          }

          int id = annotation['annotation']['id'];
          String cfi = annotation['annotation']['value'];
          String note = annotation['annotation']['note'];
          final rawContextText = annotation['contextText']?.toString();
          _lastSelectionContextText =
              (rawContextText?.trim().isEmpty ?? true) ? null : rawContextText;
          double left = (annotation['pos']['left'] as num).toDouble();
          double top = (annotation['pos']['top'] as num).toDouble();
          double right = (annotation['pos']['right'] as num).toDouble();
          double bottom = (annotation['pos']['bottom'] as num).toDouble();
          showContextMenu(
            this,
            left,
            top,
            right,
            bottom,
            note,
            cfi,
            id,
            false,
            writingMode.isVertical ? Axis.vertical : Axis.horizontal,
            contextText: _lastSelectionContextText,
          );
        });
    listen(
      handlerName: 'onSearch',
      callback: (args) {
        if (!mounted || widget.reference) return;
        Map<String, dynamic> search = args[0];
        setState(() {
          final tocSearch = ref.read(tocSearchProvider.notifier);
          if (search['process'] != null) {
            final progress = search['process'].toDouble();
            tocSearch.updateProgress(progress);
          } else {
            tocSearch.addResult(SearchResultModel.fromJson(search));
          }
        });
      },
    );
    listen(
      handlerName: 'onThoughtClick',
      callback: (args) async {
        if (!mounted ||
            _directoryOpen ||
            args.isEmpty ||
            args.first is! String ||
            _showingThoughts) {
          return;
        }
        final revision = _directoryRevision;
        final anchor = args.first as String;
        final notes = await bookNoteDao.selectBookNotesByBookId(book.id,
            includeThoughts: true);
        final source =
            notes.where((n) => n.cfi == anchor && n.hasThought).firstOrNull;
        if (source != null && mounted && revision == _directoryRevision) {
          await openThoughts(anchor, source.content);
        }
      },
    );
    listen(
      handlerName: 'renderAnnotations',
      callback: (args) {
        renderAnnotations(controller);
      },
    );
    listen(
      handlerName: 'onPushState',
      callback: (args) {
        Map<String, dynamic> state = args[0];
        if (!mounted) return;
        setState(() {
          canGoBack = state['canGoBack'];
          canGoForward = state['canGoForward'];
          showHistory = canGoBack || canGoForward;
        });
      },
    );
    listen(
      handlerName: 'onImageClick',
      callback: (args) {
        if (!mounted ||
            _directoryOpen ||
            controller != webViewController ||
            ModalRoute.of(context)?.isCurrent != true) {
          return;
        }
        final image = args[0] as String;
        final title = widget.book.title;
        Navigator.of(context).push(readerImageRoute(
          context,
          (_) => ImageViewer(image: image, bookName: title),
        ));
      },
    );
    listen(
      handlerName: 'onFootnoteOpen',
      callback: (_) {
        if (!mounted || controller != webViewController) return;
        setState(() => _footnoteOpen = true);
        widget.updateParent();
      },
    );
    listen(
      handlerName: 'onFootnoteClose',
      callback: (_) {
        if (!mounted || controller != webViewController) return;
        setState(() => _footnoteOpen = false);
        removeOverlay();
        widget.updateParent();
      },
    );
    listen(
      handlerName: 'onPullUp',
      callback: (args) {
        widget.showOrHideAppBarAndBottomBar(true);
      },
    );
    listen(
      handlerName: 'onBookmarkRendered',
      callback: (args) {
        if (!mounted || controller != webViewController) return;
        bookmarkCfi = args[0]['cfi'] ?? '';
        bookmarkExists = args[0]['exists'] == true;
        widget.updateParent();
      },
    );
    listen(
      handlerName: 'handleBookmark',
      callback: (args) async {
        Map<String, dynamic> detail = args[0]['detail'];
        bool remove = args[0]['remove'];
        String cfi = detail['cfi'] ?? '';
        double percentage = double.parse(detail['percentage'].toString());
        String content = detail['content'];

        if (remove) {
          ref.read(bookmarkProvider(widget.book.id).notifier).removeBookmark(
                cfi: cfi,
              );
          bookmarkCfi = '';
          bookmarkExists = false;
        } else {
          BookmarkModel bookmark = await ref
              .read(BookmarkProvider(widget.book.id).notifier)
              .addBookmark(
                BookmarkModel(
                  bookId: widget.book.id,
                  cfi: cfi,
                  percentage: percentage,
                  content: content,
                  chapter: chapterTitle,
                  updateTime: DateTime.now(),
                  createTime: DateTime.now(),
                ),
              );
          bookmarkCfi = cfi;
          bookmarkExists = true;
          addBookmark(bookmark);
        }
        widget.updateParent();
        setState(() {});
      },
    );
    listen(
      handlerName: 'parallelReturnTap',
      callback: (_) {
        if (mounted && _translation.mode == TranslationModeEnum.parallel) {
          _translation.setStacked(false);
          applyTranslation();
        }
      },
    );
    listen(
      handlerName: 'parallelMenu',
      callback: (_) {
        if (mounted && _translation.mode == TranslationModeEnum.parallel) {
          widget.showOrHideAppBarAndBottomBar(true);
        }
      },
    );
    listen(
        handlerName: 'replaceChapterText',
        callback: (args) async {
          if (!mounted ||
              controller != webViewController ||
              !_rules.any((r) => !r.translation)) {
            return [];
          }
          final updates = await _displayChanges(
              (args.single as List).cast<String>().toList());
          return [
            for (final entry in updates.entries)
              [entry.key, entry.value.text, entry.value.passes]
          ];
        });
    listen(
      handlerName: 'translateParallel',
      callback: (args) async {
        if (!mounted || widget.reference) return null;
        try {
          return await _displayTranslation(await _translation
              .translateParallel((args.single as List).cast<String>()));
        } catch (_) {
          // The pane provides an inline retry for each unavailable sentence.
          return null;
        }
      },
    );
    listen(
      handlerName: 'translateText',
      callback: (args) async {
        try {
          if (!mounted || widget.reference) return null;
          final sentences = args.length > 1 ? args[1] : null;
          return await _displayTranslation(await _translation.translate(
            args[0] as String,
            sentences: sentences is List ? sentences.cast<String>() : null,
          ));
        } catch (_) {
          if (mounted && !_translationErrorShown && _translation.running) {
            _translationErrorShown = true;
            AnxToast.show(L10n.of(context).readerTranslationMissing);
          }
          return null;
        }
      },
    );
  }

  Future<void> onWebViewCreated(EpubWebViewController controller) async {
    if (AnxPlatform.isAndroid) {
      unawaited(
          InAppWebViewController.setWebContentsDebuggingEnabled(kDebugMode));
    }
    if (!mounted) return;
    _pageReady = false;
    webViewController = controller;
    setHandler(controller);
  }

  void removeOverlay() {
    _selectionClearLocked = false;
    selectionRevision++;
    if (mounted && hasSelection) {
      setState(() => _selection = null);
      widget.updateParent();
    }
  }

  @override
  void initState() {
    book = widget.book;
    _enableExercises = (AnxPlatform.isAndroid || AnxPlatform.isWindows) &&
        !widget.reference &&
        book.filePath.toLowerCase().endsWith('.epub') &&
        Prefs().epubIsolatedExercises;
    if (widget.cfi == null && book.lastReadPosition.isNotEmpty) {
      percentage = book.readingPercentage;
    }
    _noteChanges =
        bookNoteDao.changesFor(book.id).listen((_) => refreshThoughts());
    _translation = EpubTranslationSession(book.id,
        bookKey: glossaryBookKey(book), cache: ReadingCache.instance);
    Prefs().addListener(_onTranslationSettingsChanged);
    CloudServiceProfile.changes.addListener(_onTranslationSettingsChanged);
    _registeredBookHandle = Server().registerBookFile(widget.book.fileFullPath);

    contextMenu = ContextMenu(
      settings: ContextMenuSettings(hideDefaultSystemContextMenuItems: true),
      onCreateContextMenu: (hitTestResult) async {
        // webViewController.execute("showContextMenu()");
      },
      onHideContextMenu: () {
        // removeOverlay();
      },
    );
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final inset = readerNavigationInset(context);
    if (_navigationInset != inset) {
      _navigationInset = inset;
      if (_initialUrl != null || _pageReady) {
        _queueStyle({'navigationInset': inset});
      }
    }
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (_reduceMotion != reduced) {
      _reduceMotion = reduced;
      if (_initialUrl != null || _pageReady) {
        _queueStyle({'reduceMotion': reduced});
      }
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    final colors = Prefs().effectiveReadTheme(dark, widget.initialThemes);
    if (backgroundColor == colors.backgroundColor &&
        textColor == colors.textColor) return;
    backgroundColor = colors.backgroundColor;
    textColor = colors.textColor;
    if (_initialUrl != null || _pageReady) changeBgimgEffect();
  }

  bool _opened = false;
  Future<void>? _lastWrite;
  String? _readingChapter;

  void _recordOpen() {
    if (_opened ||
        widget.reference ||
        (_recoveryCfi == null && (widget.cfi != null || widget.resumeAtCfi)) ||
        cfi.isEmpty) {
      return;
    }
    _opened = true;
    if (_recoveryCfi != null) {
      // Reopening is a visit, not permission to overwrite the previous
      // position or relabel that position with the first chapter's title.
      _lastWrite = _touchBook();
      return;
    }
    _readingChapter = chapterTitle;
    if (book.lastReadPosition.isEmpty) {
      // A one-page book may be finished without a single page turn.
      _lastWrite = _writePosition(cfi, percentage, onlyIfUnread: true);
    } else {
      _lastWrite = _touchBook();
    }
  }

  Future<void> _touchBook() async {
    final now = DateTime.now();
    if (!await bookDao.recordReadingOpen(book, now)) return;
    if (mounted) ref.read(bookListProvider.notifier).scheduleProgressRefresh();
  }

  // Write the confirmed target immediately. A later layout, background or
  // system-back callback must never substitute the screen's current range.
  Future<void> _recordPosition(String position, double fraction) async {
    if (widget.reference ||
        _checkingPassage ||
        position.isEmpty ||
        (widget.cfi != null && _recoveryCfi == null && !_resumeTargetAccepted)) {
      return;
    }
    _opened = true;
    _readingChapter = chapterTitle;
    _lastWrite = _writePosition(position, fraction);
    await _lastWrite;
  }

  Future<void> _writePosition(String position, double fraction,
      {bool onlyIfUnread = false}) async {
    final now = DateTime.now();
    final saved = await bookDao.updateReadingProgress(
      bookId: book.id,
      expectedFilePath: book.filePath,
      expectedMd5: book.md5,
      lastReadPosition: position,
      readingPercentage: fraction,
      onlyIfUnread: onlyIfUnread,
      updateTime: now,
    );
    if (!saved) return;
    book.lastReadPosition = position;
    book.readingPercentage = fraction;
    book.updateTime = now;
    book.lastReadAt = now;

    if (mounted) {
      ref.read(bookListProvider.notifier).scheduleProgressRefresh();
    }
  }

  Future<void> saveReadingProgress({bool cacheChapter = true}) async {
    Future<void>? pending;
    do {
      pending = _lastWrite;
      if (pending == null) return;
      await pending;
    } while (pending != _lastWrite);
    final chapter = _readingChapter;
    if (cacheChapter && chapter != null) {
      await LocalBookChapter.save(book, chapter);
    }
  }

  @override
  void dispose() {
    _narration?.clear();
    _noteChanges.cancel();
    _outlineChanges?.cancel();
    _epubChanges?.cancel();
    Prefs().removeListener(_onTranslationSettingsChanged);
    CloudServiceProfile.changes.removeListener(_onTranslationSettingsChanged);
    _translation.close();
    Server().unregisterBookHandle(_registeredBookHandle?.handle);
    _registeredBookHandle = null;
    pageInput.dispose();
    if (_styleFrame != null)
      WidgetsBinding.instance.cancelFrameCallbackWithId(_styleFrame!);
    _resetSeek();
    saveReadingProgress();
    _selection = null;
    _pageReady = false;
    super.dispose();
  }

  InAppWebViewSettings initialSettings = InAppWebViewSettings(
    pluginScriptsForMainFrameOnly: true,
    javaScriptBridgeForMainFrameOnly: true,
    javaScriptHandlersForMainFrameOnly: true,
    supportZoom: false,
    transparentBackground: true,
    isInspectable: kDebugMode,
    useHybridComposition: true,
  );

  bool get isDarkMode => Theme.of(context).brightness == Brightness.dark;

  void changeReadingInfo() {
    setState(() {});
  }

  Widget _buildHistoryCapsule() {
    final l10n = L10n.of(context);
    final buttonColor = Color(int.parse('0x$textColor')).withAlpha(200);

    // Common button style for all history navigation buttons
    final buttonStyle = TextButton.styleFrom(
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 0),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(32),
      ),
    );

    // Helper method to create history navigation buttons
    Widget createHistoryButton(
        IconData icon, String label, VoidCallback onPressed) {
      return TextButton.icon(
        icon: Icon(icon, size: 18, color: buttonColor),
        label: Text(label, style: TextStyle(color: buttonColor, fontSize: 14)),
        onPressed: onPressed,
        style: buttonStyle,
      );
    }

    // Build buttons list
    final List<Widget> buttons = [];

    if (canGoBack) {
      buttons.add(createHistoryButton(
        Icons.arrow_back,
        l10n.historyBack,
        backHistory,
      ));
    }

    buttons.add(createHistoryButton(
      Icons.close,
      l10n.historyClose,
      () => setState(() => showHistory = false),
    ));

    if (canGoForward) {
      buttons.add(createHistoryButton(
        Icons.arrow_forward,
        l10n.historyForward,
        forwardHistory,
      ));
    }
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.only(bottom: 40 + _navigationInset),
        child: Container(
          height: 32,
          decoration: BoxDecoration(
            color:
                Theme.of(context).colorScheme.surfaceContainer.withAlpha(240),
            borderRadius: BorderRadius.circular(32),
            border: Border.all(
              color: Theme.of(context).colorScheme.outline,
              width: 0.5,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: buttons,
          ),
        ),
      ),
    );
  }

  Future<int>? _battery;
  DateTime? _batteryRead;
  int? _lastBatteryLevel;
  @visibleForTesting
  DateTime Function() batteryClock = DateTime.now;

  Future<int> _batteryLevel() {
    final now = batteryClock();
    if (_batteryRead == null ||
        now.difference(_batteryRead!).abs() >= const Duration(minutes: 1)) {
      _batteryRead = now;
      _battery = Battery().batteryLevel.then((value) {
        _lastBatteryLevel = value;
        return value;
      });
    }
    return _battery!;
  }

  Widget readingInfoWidget() {
    if (chapterCurrentPage == 0 && percentage == 0.0) {
      return const SizedBox();
    }

    final readingInfoColor = Color(int.parse('0x$textColor')).withAlpha(150);
    final iconColor = Color(int.parse('0x$textColor'));

    late final batteryLevel = _batteryLevel();

    Widget getWidget(ReadingInfoEnum readingInfoEnum, TextStyle textStyle) {
      final batteryTextStyle = TextStyle(
        color: iconColor,
        fontSize: (textStyle.fontSize ?? 10) - 1,
      );
      final batteryIconSize = (textStyle.fontSize ?? 10) * 2.7;

      final chapterTitleWidget = Text(
        (chapterCurrentPage == 1 ? widget.book.title : chapterTitle),
        style: textStyle,
      );

      final chapterProgressWidget = Text(
        '$chapterCurrentPage/$chapterTotalPages',
        style: textStyle,
      );

      final bookProgressWidget =
          Text('${(percentage * 100).toStringAsFixed(2)}%', style: textStyle);

      final timeWidget = MinuteClock(textStyle: textStyle);

      late final batteryWidget = FutureBuilder(
          future: batteryLevel,
          initialData: _lastBatteryLevel,
          builder: (context, snapshot) {
            if (snapshot.hasData) {
              return Stack(
                alignment: Alignment.center,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                        0, (textStyle.fontSize ?? 10) * 0.08, 2, 0),
                    child: Text('${snapshot.data}', style: batteryTextStyle),
                  ),
                  Icon(
                    HeroIcons.battery_0,
                    size: batteryIconSize,
                    color: iconColor,
                  ),
                ],
              );
            } else {
              return SizedBox.square(dimension: batteryIconSize);
            }
          });

      Widget batteryAndTimeWidget() => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              batteryWidget,
              const SizedBox(width: 5),
              timeWidget,
            ],
          );

      switch (readingInfoEnum) {
        case ReadingInfoEnum.chapterTitle:
          return chapterTitleWidget;
        case ReadingInfoEnum.chapterProgress:
          return chapterProgressWidget;
        case ReadingInfoEnum.bookProgress:
          return bookProgressWidget;
        case ReadingInfoEnum.battery:
          return batteryWidget;
        case ReadingInfoEnum.time:
          return timeWidget;
        case ReadingInfoEnum.batteryAndTime:
          return batteryAndTimeWidget();
        case ReadingInfoEnum.none:
          return const SizedBox(width: 30);
      }
    }

    final readingInfo = Prefs().readingInfo;

    final headerTextStyle = TextStyle(
      color: readingInfoColor,
      fontSize: readingInfo.header.fontSize,
    );
    final footerTextStyle = TextStyle(
      color: readingInfoColor,
      fontSize: readingInfo.footer.fontSize,
    );

    List<Widget> headerWidgets = [
      getWidget(readingInfo.header.left, headerTextStyle),
      getWidget(readingInfo.header.center, headerTextStyle),
      getWidget(readingInfo.header.right, headerTextStyle),
    ];

    List<Widget> footerWidgets = [
      getWidget(readingInfo.footer.left, footerTextStyle),
      getWidget(readingInfo.footer.center, footerTextStyle),
      getWidget(readingInfo.footer.right, footerTextStyle),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(
            top: readingInfo.header.verticalMargin,
            left: readingInfo.header.leftMargin,
            right: readingInfo.header.rightMargin,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: headerWidgets,
          ),
        ),
        const Spacer(),
        Padding(
          padding: EdgeInsets.only(
            bottom: readingInfo.footer.verticalMargin + _navigationInset,
            left: readingInfo.footer.leftMargin,
            right: readingInfo.footer.rightMargin,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: footerWidgets,
          ),
        ),
      ],
    );
  }

  Widget buildWebviewWithIOSWorkaround(
      BuildContext context, String url, String initialCfi) {
    final generatedUrl = _initialUrl ??= generateUrl(
      url,
      initialCfi,
      navigationInset: _navigationInset,
      initialTargetText:
          _hasDisplayed || _recoveryCfi != null ? null : widget.initialTargetText,
      replaceText: _rules.any((r) => !r.translation),
      reduceMotion: _reduceMotion,
      backgroundColor: backgroundColor,
      textColor: textColor,
      isDarkMode: Theme.of(context).brightness == Brightness.dark,
    );

    final revision = _displayRevision;
    final webView = EpubWebView(
      url: generatedUrl,
      initialSettings: initialSettings,
      contextMenu: contextMenu,
      onWebViewCreated: (controller) {
        if (revision == _displayRevision && !_rendererLost) {
          return onWebViewCreated(controller);
        }
      },
      onRendererLost: () => _onRendererLost(revision),
      onConsoleMessage: webviewConsoleMessage,
    );

    if (!AnxPlatform.isIOS) {
      return SizedBox.expand(child: webView);
    }

    return SizedBox.expand(
      child: Stack(
        children: [
          webView,
          Positioned.fill(
            child: PointerInterceptor(
              intercepting: !_isTopOfNavigationStack,
              debug: false,
              child: const SizedBox.expand(),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_rendererLost) {
      final strings = L10n.of(context);
      final resume = !_hasDisplayed &&
          _recoveryCfi == null &&
          !widget.reference &&
          widget.cfi != null &&
          book.lastReadPosition.isNotEmpty;
      return Scaffold(
        body: WebViewInterrupted(
          message: switch (_openingError) {
            _OpeningError.position => strings.readerPositionUnavailable,
            _OpeningError.book => strings.readerOpenFailed,
            null => null,
          },
          recovery: _openingError != _OpeningError.position ? null : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                onPressed: () => setState(() {
                  _recoveryCfi = resume ? book.lastReadPosition : '';
                  cfi = '';
                  _rendererLost = false;
                }),
                child: Text(resume
                    ? strings.readerReturnToSaved
                    : strings.readerOpenFromStart),
              ),
              if (!widget.reference)
                Text(strings.readerRecoveryNotice, textAlign: TextAlign.center),
            ],
          ),
          onBack:
              widget.reference ? null : () => Navigator.of(context).maybePop(),
          onRetry: () => setState(() => _rendererLost = false),
        ),
      );
    }
    _registeredBookHandle ??=
        Server().registerBookFile(widget.book.fileFullPath);
    String url = _registeredBookHandle!.url;
    String initialCfi = _hasDisplayed && cfi.isNotEmpty
        ? cfi
        : _recoveryCfi ?? widget.cfi ?? widget.book.lastReadPosition;

    final historyVisible = !focusedReading && showHistory;
    return Listener(
      onPointerSignal: pageInput.onSignal,
      child: Scaffold(
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            KeyedSubtree(
                key: ValueKey(_displayRevision),
                child: buildWebviewWithIOSWorkaround(context, url, initialCfi)),
            readingInfoWidget(),
            IgnorePointer(
              ignoring: !historyVisible,
              child: AnimatedOpacity(
                opacity: historyVisible ? 1 : 0,
                duration: _reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 150),
                child: _buildHistoryCapsule(),
              ),
            ),
            if (_selection case final builder?)
              Positioned.fill(
                  child: LayoutBuilder(
                      builder: (_, constraints) =>
                          builder(Offset.zero & constraints.biggest))),
          ],
        ),
      ),
    );
  }
}
