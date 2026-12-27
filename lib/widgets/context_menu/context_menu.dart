import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/widgets/context_menu/excerpt_menu.dart';
import 'package:anx_reader/widgets/context_menu/search_menu.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

Future<void> showContextMenu(
    EpubPlayerState playerKey,
    double left,
    double top,
    double right,
    double bottom,
    String annoContent,
    String annoCfi,
    int? annoId,
    bool footnote,
    Axis axis,
    {String? contextText}) async {
  if (!playerKey.mounted) return;
  final revision = playerKey.selectionRevision;
  bool isNewNote = false;

  final quote = AiReadingQuoteContext(
    selectedText: annoContent,
    bookId: playerKey.book.id,
    bookTitle: playerKey.book.title,
    chapterTitle: playerKey.chapterTitle,
    cfi: annoCfi,
    existingNoteId: annoId,
  );
  if (Prefs().autoMarkSelection &&
      annoId == null &&
      quote.hasText &&
      annoCfi.trim().isNotEmpty) {
    final note = await editSelectionNote(quote, (latest) => latest.readerNote);
    if (!playerKey.mounted || revision != playerKey.selectionRevision) return;
    playerKey.addAnnotation(note);
    annoId = note.id;
    isNewNote = true;
  }

  final selection = annoId == null && !footnote && annoCfi.isNotEmpty
      ? ReadingSelection(quote, playerKey.adjustSelection,
          contextText: contextText)
      : null;

  void onClose() {
    playerKey.webViewController.execute('clearSelection()');
    playerKey.removeOverlay();
    playerKey.restoreReaderFocus();
  }

  playerKey.showSelection((viewport) => SelectionPopup(
        key: ValueKey(revision),
        owner: playerKey,
        viewport: viewport,
        bounds: Rect.fromLTRB(left, top, right, bottom),
        axis: axis,
        quote: quote,
        selection: selection,
        annoId: annoId,
        footnote: footnote,
        contextText: contextText,
        onClose: onClose,
        autoTranslate: !isNewNote && CloudTranslateProvider.autoSelection,
      ));
}

/// Layout and hit testing are limited to the card. The surrounding WebView
/// still owns the handles, selection drags and taps outside the card.
class SelectionPopup extends StatefulWidget {
  const SelectionPopup({
    super.key,
    this.owner,
    required this.viewport,
    required this.bounds,
    required this.quote,
    required this.onClose,
    this.axis = Axis.horizontal,
    this.selection,
    this.annoId,
    this.footnote = false,
    this.contextText,
    this.autoTranslate = false,
    this.request,
  });
  final EpubPlayerState? owner;
  final Rect viewport;
  final Rect bounds;
  final Axis axis;
  final AiReadingQuoteContext quote;
  final ReadingSelection? selection;
  final int? annoId;
  final bool footnote;
  final String? contextText;
  final VoidCallback onClose;
  final bool autoTranslate;
  final SelectionRequest? request;

  @override
  State<SelectionPopup> createState() => _SelectionPopupState();
}

class _SelectionPopupState extends State<SelectionPopup> {
  late ReadingSelection? _selection = widget.selection;
  late SelectionMode? _mode =
      widget.autoTranslate ? SelectionMode.translate : null;
  final _result = GlobalKey<TranslationMenuState>();
  AiReadingQuoteContext get _quote => _selection?.quote ?? widget.quote;
  String? _search;
  bool _more = false;

  @override
  void dispose() {
    if (_search != null) {
      widget.owner?.setSelectionClearLocked(false);
    }
    super.dispose();
  }

  void _switch(SelectionMode? mode, {String? search}) {
    if ((_search != null) != (search != null)) {
      widget.owner?.setSelectionClearLocked(search != null);
    }
    setState(() {
      _more = false;
      _mode = mode;
      _search = search;
    });
  }

  Future<void> _openCompanion({String? answer}) async {
    final l = L10n.of(context);
    final reader = readingPageKey.currentState;
    final source = _quote;
    final label = _mode == SelectionMode.explain
        ? l.selectionExplain
        : l.selectionTranslate;
    String? title;
    try {
      title = await reader?.selectionTopic();
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(l.failedToLoadHistoryTip)));
      return;
    }
    if (!mounted || _quote.cfi != source.cfi) return;
    var includeQuote = true;
    var includeAnswer = answer != null;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          scrollable: true,
          title: Text(l.selectionAskDialogTitle),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(title?.isNotEmpty == true ? title! : l.aiHistoryNewTopic,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium),
            Text(l.selectionAskDialogTarget),
            CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.selectionAskIncludeQuote),
                value: includeQuote,
                onChanged: (value) =>
                    update(() => includeQuote = value == true)),
            if (answer != null)
              CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.selectionAskIncludeResult),
                  value: includeAnswer,
                  onChanged: (value) =>
                      update(() => includeAnswer = value == true)),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed: includeQuote || includeAnswer
                    ? () => Navigator.pop(dialogContext, true)
                    : null,
                child: Text(l.commonConfirm)),
          ],
        ),
      ),
    );
    if (approved != true ||
        !mounted ||
        reader == null ||
        !reader.mounted ||
        _quote.cfi != source.cfi) return;
    final quote = AiReadingQuoteContext(
      selectedText: includeQuote ? source.selectedText : null,
      bookId: source.bookId,
      bookTitle: source.bookTitle,
      chapterTitle: source.chapterTitle,
      cfi: source.cfi,
      pageNumber: source.pageNumber,
      existingNoteId: widget.annoId,
      quickResult: includeAnswer && answer != null ? '$label · $answer' : null,
    );
    reader.releaseReaderFocusForChrome();
    widget.onClose();
    reader.showAiChat(quoteContext: quote);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final colors = Theme.of(context).colorScheme;
    final ink = Prefs().eInkMode;
    final viewport = widget.viewport;
    final bounds = _selection?.bounds ?? widget.bounds;
    final anchor = Rect.fromLTRB(
        viewport.left + bounds.left * viewport.width,
        viewport.top + bounds.top * viewport.height,
        viewport.left + bounds.right * viewport.width,
        viewport.top + bounds.bottom * viewport.height);
    final safe = viewport.intersect(Rect.fromLTRB(
        media.padding.left,
        media.padding.top,
        media.size.width - media.padding.right,
        media.size.height -
            math.max(media.padding.bottom, media.viewInsets.bottom)));
    if (safe.isEmpty) return const SizedBox.shrink();
    return PopScope(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (popped) return;
          if (_more) {
            setState(() => _more = false);
          } else if (_search != null || _mode != null) {
            _switch(null);
          } else {
            widget.onClose();
          }
        },
        child: CustomSingleChildLayout(
          delegate: _PopupPosition(safe, anchor, widget.axis, widget.footnote),
          child: PointerInterceptor(
            child: Material(
              key: const ValueKey('selection-card'),
              color: ink ? Colors.white : colors.surface,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18),
                  side: BorderSide(
                      color: ink ? Colors.black : colors.outlineVariant)),
              clipBehavior: Clip.antiAlias,
              elevation: ink ? 0 : 4,
              shadowColor: Colors.black.withValues(alpha: .30),
              child: LayoutBuilder(builder: (context, constraints) {
                final tools = ExcerptMenu(
                  key: ValueKey(_quote.cfi),
                  owner: widget.owner,
                  expanded: _more,
                  onExpand: (show) => setState(() => _more = show),
                  selection: _selection,
                  onRangeChanged: (value) {
                    _selection = value;
                    _switch(null);
                  },
                  annoCfi: _quote.cfi!,
                  annoContent: _quote.selectedText!,
                  id: widget.annoId,
                  onClose: widget.onClose,
                  footnote: widget.footnote,
                  mode: _mode,
                  toggleTranslationMenu: _switch,
                  openCompanion: _openCompanion,
                  followUp: () {
                    final answer = _result.currentState?.completedResult;
                    return () => _openCompanion(answer: answer);
                  },
                  toggleSearchMenu: ({show, query}) =>
                      _switch(null, search: show == true ? query : null),
                  showRanges: _mode == null && _search == null,
                );
                final content = _mode != null
                    ? TranslationMenu(
                        key: _result,
                        bookId: _quote.bookId,
                        content: _quote.selectedText!,
                        contextText:
                            _selection?.contextText ?? widget.contextText,
                        scope: _selection?.scope,
                        mode: _mode!,
                        request: widget.request,
                        onCollapse: () => _switch(null))
                    : _search != null
                        ? Row(children: [
                            SearchMenu(
                                query: _search!,
                                onCollapse: () => _switch(null),
                                decoration: const BoxDecoration(),
                                axis: Axis.horizontal)
                          ])
                        : null;
                return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: constraints.maxHeight *
                                  (content == null ? 1 : .50)),
                          child: SingleChildScrollView(child: tools)),
                      if (widget.autoTranslate && Prefs().autoMarkSelection)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: Text(L10n.of(context).selectionAutoBothEffects,
                              style: Theme.of(context).textTheme.bodySmall),
                        ),
                      if (content != null) Flexible(child: content),
                    ]);
              }),
            ),
          ),
        ));
  }
}

class _PopupPosition extends SingleChildLayoutDelegate {
  _PopupPosition(this.safe, this.anchor, this.axis, this.footnote);
  final Rect safe;
  final Rect anchor;
  final Axis axis;
  final bool footnote;
  // Leave the native selection handle below the last line unobstructed.
  double get _below => safe.bottom - anchor.bottom - 44;
  double get _above => anchor.top - safe.top - 26;
  double get _left => anchor.left - safe.left - 32;
  double get _right => safe.right - anchor.right - 32;
  bool get _side => axis == Axis.vertical && math.max(_left, _right) >= 300;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final available = _side ? math.max(_left, _right) : safe.width - 24;
    final width = available.clamp(0.0, 384.0);
    final height = math.max(0.0, safe.height - 24);
    final space = math.max(_above, _below);
    // If neither side has room to read, allow overlap but keep the excerpt
    // accessible in the panel. Keep a fixed side while results stream in.
    final limit = !_side && space >= 268 ? space : height;
    return BoxConstraints(
        maxHeight: math.min(footnote ? 360.0 : 520.0, math.min(height, limit)),
        minWidth: width,
        maxWidth: width);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = _side
        ? (_left > _right
            ? anchor.left - childSize.width - 20
            : anchor.right + 20)
        : anchor.center.dx - childSize.width / 2;
    final y = _side
        ? anchor.center.dy - childSize.height / 2
        : _below >= _above
            ? anchor.bottom + 32
            : anchor.top - childSize.height - 14;
    return Offset(
        x.clamp(safe.left + 12,
            math.max(safe.left + 12, safe.right - childSize.width - 12)),
        y.clamp(safe.top + 12,
            math.max(safe.top + 12, safe.bottom - childSize.height - 12)));
  }

  @override
  bool shouldRelayout(_PopupPosition old) =>
      safe != old.safe ||
      anchor != old.anchor ||
      axis != old.axis ||
      footnote != old.footnote;
}
