import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/search_display_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/context_menu/reader_note_menu.dart';
import 'package:anx_reader/widgets/context_menu/search_menu.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:url_launcher/url_launcher.dart';

/// Resolved viewport placement for [PdfContextMenuOverlay] so the floating
/// toolbar always hugs right above or below the active selection / annotation
/// (matching EPUB's `showContextMenu` behavior).
class PdfContextMenuPlacement {
  const PdfContextMenuPlacement({
    required this.left,
    this.top,
    this.bottom,
    required this.maxWidth,
    required this.maxHeight,
    required this.placedAbove,
  });

  final double left;
  final double? top;
  final double? bottom;
  final double maxWidth;
  final double maxHeight;
  final bool placedAbove;

  static PdfContextMenuPlacement resolve({
    required Offset selectionTopCenter,
    required double selectionBottomY,
    required Size viewportSize,
    double topSafeInset = 0,
    double bottomSafeInset = 0,
    double keyboardInset = 0,
    double preferredPanelHeight = 140,
  }) {
    final double maxWidth =
        math.min(360.0, math.max(200.0, viewportSize.width - 24));
    final double safeTop = topSafeInset + 12.0;
    final double safeBottom = math.max(bottomSafeInset, keyboardInset) + 12.0;
    final double usableHeight =
        math.max(120.0, viewportSize.height - safeTop - safeBottom);

    final double left = (selectionTopCenter.dx - maxWidth / 2)
        .clamp(12.0, math.max(12.0, viewportSize.width - maxWidth - 12));

    final double selTop = selectionTopCenter.dy.clamp(
      safeTop,
      viewportSize.height - safeBottom,
    );
    final double selBottom = math
        .max(selTop, selectionBottomY)
        .clamp(selTop, viewportSize.height - safeBottom);

    const double gapAbove = 14.0;
    // Extra clearance below selection to avoid covering Android touch handles.
    const double gapBelow = 28.0;

    final double spaceAbove = math.max(0.0, selTop - safeTop - gapAbove);
    final double spaceBelow = math.max(
      0.0,
      (viewportSize.height - safeBottom) - (selBottom + gapBelow),
    );

    // Prefer placing above the selection (like EPUB / native toolbars) if there
    // is enough room for the action bar, or if above has more space than below.
    final bool placeAbove =
        spaceAbove >= preferredPanelHeight || spaceAbove >= spaceBelow;

    if (placeAbove && spaceAbove >= 64.0) {
      final double bottom = (viewportSize.height - selTop + gapAbove).clamp(
          safeBottom,
          math.max(safeBottom, viewportSize.height - safeTop - 64.0));
      final double maxHeight = math.min(
          460.0, math.max(64.0, viewportSize.height - bottom - safeTop));
      return PdfContextMenuPlacement(
        left: left,
        bottom: bottom,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        placedAbove: true,
      );
    }

    final double top = (selBottom + gapBelow).clamp(
      safeTop,
      math.max(safeTop, viewportSize.height - safeBottom - 64.0),
    );
    final double maxHeight = math.min(
      460.0,
      math.max(64.0, (viewportSize.height - safeBottom) - top),
    );
    return PdfContextMenuPlacement(
      left: left,
      top: top,
      maxWidth: maxWidth,
      maxHeight: math.min(maxHeight, usableHeight),
      placedAbove: false,
    );
  }
}

/// The three PDF selection menus share one reader-level Back/Escape handler.
/// Do not put an entry on the route: explicit book exit and drawer history
/// must remain independent of a transient translation or search.
class PdfSelectionResults {
  _PdfContextMenuOverlayState? _active;

  bool dismiss() {
    final active = _active;
    if (active == null) return false;
    active._collapse();
    return true;
  }
}

/// Floating selection & annotation menu tailored for native PDF reading.
///
/// Reuses Anx Reader's existing `TranslationMenu`, `SearchMenu`,
/// `ReaderNoteMenu`, `ExcerptShareService`, `bookNoteDao`, and AI chat panel
/// without coupling to `epubPlayerKey` or WebView controllers.
class PdfContextMenuOverlay extends StatefulWidget {
  const PdfContextMenuOverlay({
    super.key,
    required this.book,
    required this.chapterTitle,
    required this.selectedText,
    required this.anchorCfi,
    required this.anchorPoint,
    this.selectionBottomY,
    required this.viewportSize,
    this.dismissOnBackgroundTap = true,
    this.existingNoteId,
    this.results,
    this.contextText,
    this.allowCopy = true,
    this.isOcr = false,
    this.isCrossPageSelection = false,
    required this.onNoteSaved,
    required this.onNoteDeleted,
    required this.onAskAi,
    required this.onNarrateFromHere,
    required this.onDismiss,
  });

  final Book book;
  final String chapterTitle;
  final String selectedText;
  final String anchorCfi;
  final Offset anchorPoint;
  final double? selectionBottomY;
  final Size viewportSize;
  final bool dismissOnBackgroundTap;
  final int? existingNoteId;
  final PdfSelectionResults? results;
  final String? contextText;
  final bool allowCopy;
  final bool isOcr;
  final bool isCrossPageSelection;
  final ValueChanged<BookNote> onNoteSaved;
  final ValueChanged<BookNote> onNoteDeleted;
  final ValueChanged<AiReadingQuoteContext> onAskAi;
  final Future<void> Function(String anchorCfi) onNarrateFromHere;
  final VoidCallback onDismiss;

  @override
  State<PdfContextMenuOverlay> createState() => _PdfContextMenuOverlayState();
}

class _PdfContextMenuOverlayState extends State<PdfContextMenuOverlay> {
  TextEditingController? _draft;
  late final Future<void> _initialMark;
  bool _saving = false;
  BookNote? _currentNote;
  int? _noteId;
  late String _annoType;
  late String _annoColor;
  bool _deleteConfirm = false;
  SelectionMode? _selectionMode;
  bool _showSearch = false;
  bool get _hasResult => _selectionMode != null || _showSearch;

  void _result(SelectionMode? mode, {bool search = false}) {
    _selectionMode = mode;
    _showSearch = search;
    if (_hasResult) {
      widget.results?._active = this;
    } else {
      _detach();
    }
  }

  void _detach() {
    if (widget.results?._active == this) widget.results?._active = null;
  }

  void _collapse() => setState(() => _result(null));

  @override
  void dispose() {
    _detach();
    _draft?.dispose();
    super.dispose();
  }

  AiReadingQuoteContext get _quote => AiReadingQuoteContext(
        selectedText: widget.selectedText,
        bookId: widget.book.id,
        bookTitle: widget.book.title,
        chapterTitle: widget.chapterTitle,
        cfi: widget.anchorCfi,
        existingNoteId: _noteId,
        pageNumber:
            PdfLocator.decodeSelectionAnchor(widget.anchorCfi)?.startPage,
      );

  void _expand(AiReadingQuoteContext quote) {
    widget.onDismiss();
    widget.onAskAi(quote);
  }

  @override
  void initState() {
    super.initState();
    _annoType = Prefs().annotationType;
    _annoColor = Prefs().annotationColor;
    _noteId = widget.existingNoteId;
    // OCR handles rebuild this menu as the range changes. Wait for an
    // explicit action before translating or creating a synced note.
    if (!widget.isOcr &&
        widget.existingNoteId == null &&
        CloudTranslateProvider.autoSelection) {
      _result(SelectionMode.translate);
    }
    _initialMark = _initNote();
  }

  void _useMark(BookNote note) {
    _currentNote = note;
    _noteId = note.id;
    _annoType = note.type;
    _annoColor = note.color;
  }

  Future<void> _initNote() async {
    if (widget.existingNoteId != null) {
      try {
        final note =
            await bookNoteDao.selectBookNoteById(widget.existingNoteId!);
        if (!mounted ||
            note.bookId != widget.book.id ||
            note.cfi != widget.anchorCfi) {
          return;
        }
        setState(() {
          _useMark(note);
          if (note.readerNote != null && note.readerNote!.isNotEmpty) {
            _draft = TextEditingController(text: note.readerNote);
          }
        });
      } catch (_) {}
      return;
    }

    if (!widget.isOcr &&
        Prefs().autoMarkSelection &&
        widget.anchorCfi.isNotEmpty &&
        !widget.isCrossPageSelection) {
      await _persistNote(color: _annoColor, type: _annoType);
    }
  }

  Future<void> _openEditor() async {
    _collapse();
    if (_draft != null) return;
    try {
      await _initialMark;
      if (!mounted || _draft != null) return;
      if (_noteId != null && _currentNote == null) {
        throw StateError('Original annotation unavailable');
      }
      if (_currentNote == null) {
        // Selecting an already marked range can arrive without a note ID.
        // Look up that range without creating a mark or updating its style.
        final notes = await bookNoteDao.selectBookNoteByCfiAndBookId(
            widget.anchorCfi, widget.book.id);
        if (!mounted || _draft != null) return;
        if (_currentNote == null && notes.isNotEmpty) {
          _useMark(notes.last);
        }
      }
      setState(
          () => _draft = TextEditingController(text: _currentNote?.readerNote));
    } catch (_) {
      if (mounted) AnxToast.show(L10n.of(context).inlineCompanionSaveFailed);
    }
  }

  Future<void> _saveDraft() async {
    // The transaction may run after the reader has closed this selection.
    final original = _currentNote ?? _mark();
    final text = _draft!.text.trim();
    if (_saving || text == (original.readerNote ?? '').trim()) return;
    setState(() => _saving = true);
    try {
      final saved = await bookNoteDao.editReaderNote(
        bookId: original.bookId,
        cfi: original.cfi,
        create: original.id == null ? () => original : null,
        edit: (latest) {
          if (latest.id != original.id ||
              latest.readerNote != original.readerNote) {
            throw StateError('The annotation changed while editing');
          }
          return text;
        },
      );
      if (!mounted) return;
      widget.onNoteSaved(saved);
      widget.onDismiss();
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      AnxToast.show(L10n.of(context).inlineCompanionSaveFailed);
    }
  }

  BookNote _mark({String? color, String? type}) {
    final now = DateTime.now();
    final resolvedType = type ?? _currentNote?.type ?? _annoType;
    final resolvedColor = color ?? _currentNote?.color ?? _annoColor;

    return BookNote(
      id: _noteId ?? _currentNote?.id,
      bookId: widget.book.id,
      content: _currentNote?.content.isNotEmpty == true
          ? _currentNote!.content
          : widget.selectedText,
      cfi: _currentNote?.cfi ?? widget.anchorCfi,
      chapter: _currentNote?.chapter.isNotEmpty == true
          ? _currentNote!.chapter
          : widget.chapterTitle,
      type: resolvedType,
      color: resolvedColor,
      readerNote: _currentNote?.readerNote,
      createTime: _currentNote?.createTime ?? now,
      updateTime: now,
    );
  }

  Future<void> _persistNote({String? color, String? type}) async {
    final note = _mark(color: color, type: type);
    final id = await bookNoteDao.save(note);
    note.setId(id);
    widget.onNoteSaved(note);

    if (mounted) setState(() => _useMark(note));
  }

  Future<void> _handleDelete() async {
    if (!_deleteConfirm) {
      setState(() => _deleteConfirm = true);
      return;
    }
    final existing = _currentNote;
    final targetId = _noteId ?? widget.existingNoteId;
    if (targetId != null) {
      await bookNoteDao.deleteBookNoteById(targetId);
      if (existing != null) {
        widget.onNoteDeleted(existing);
      } else {
        widget.onNoteDeleted(
          BookNote(
            id: targetId,
            bookId: widget.book.id,
            content: widget.selectedText,
            cfi: widget.anchorCfi,
            chapter: widget.chapterTitle,
            type: _annoType,
            color: _annoColor,
            updateTime: DateTime.now(),
          ),
        );
      }
    }
    widget.onDismiss();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final keyboardInset = mediaQuery.viewInsets.bottom;
    final decoration = BoxDecoration(
      color: Prefs().eInkMode
          ? Colors.white
          : theme.colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(12),
      boxShadow: [
        if (!Prefs().eInkMode)
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.14),
            blurRadius: 12,
            offset: const Offset(0, 4),
          )
        else
          const BoxShadow(color: Colors.black, spreadRadius: 1),
      ],
    );

    final bool hasExpandedPanel = _draft != null || _hasResult;
    final placement = PdfContextMenuPlacement.resolve(
      selectionTopCenter: widget.anchorPoint,
      selectionBottomY: widget.selectionBottomY ?? widget.anchorPoint.dy,
      viewportSize: widget.viewportSize,
      topSafeInset: mediaQuery.padding.top,
      bottomSafeInset: mediaQuery.padding.bottom,
      keyboardInset: keyboardInset,
      preferredPanelHeight: hasExpandedPanel ? 260.0 : 120.0,
    );

    final bool canAnnotate =
        widget.anchorCfi.isNotEmpty && !widget.isCrossPageSelection;

    return Stack(
      children: [
        if (widget.dismissOnBackgroundTap)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: widget.onDismiss,
            ),
          ),
        Positioned(
          left: placement.left,
          top: placement.top,
          bottom: placement.bottom,
          child: Material(
            color: Colors.transparent,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: placement.maxWidth,
                maxHeight: placement.maxHeight,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Primary action bar
                  Container(
                    decoration: decoration,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (widget.allowCopy)
                            _actionItem(
                              icon: EvaIcons.copy,
                              label: l10n.contextMenuCopy,
                              onTap: () {
                                Clipboard.setData(
                                  ClipboardData(text: widget.selectedText),
                                );
                                AnxToast.show(l10n.notesPageCopied);
                                widget.onDismiss();
                              },
                            ),
                          if (!widget.isCrossPageSelection &&
                              widget.selectedText.trim().isNotEmpty &&
                              (PdfLocator.decodeSelectionAnchor(
                                          widget.anchorCfi) !=
                                      null ||
                                  PdfLocator.decodeRegionAnchor(
                                          widget.anchorCfi) !=
                                      null))
                            _actionItem(
                              icon: Icons.edit_note_rounded,
                              label: l10n.thoughtWrite,
                              onTap: () {
                                // Capture the exact text range or OCR rectangle
                                // before clearing pdfrx's transient selection.
                                final quote = _quote;
                                widget.onDismiss();
                                showThoughts(context, widget.book, quote,
                                    write: true, allowAI: true);
                              },
                            ),
                          if (EnvVar.enableAIFeature)
                            _actionItem(
                              icon: EvaIcons.message_circle_outline,
                              label: l10n.navBarAI,
                              onTap: () => _expand(_quote),
                            ),
                          _actionItem(
                            icon: EvaIcons.globe,
                            label: l10n.contextMenuSearch,
                            onTap: () {
                              final mode = Prefs().searchDisplayMode;
                              final engine = Prefs().selectedSearchEngine;
                              final url = engine.buildUrl(widget.selectedText);
                              switch (mode) {
                                case SearchDisplayMode.popup:
                                  setState(() =>
                                      _result(null, search: !_showSearch));
                                case SearchDisplayMode.fullScreen:
                                  openFullScreenSearch(
                                      context, widget.selectedText);
                                  widget.onDismiss();
                                case SearchDisplayMode.external:
                                  widget.onDismiss();
                                  launchUrl(
                                    Uri.parse(url),
                                    mode: LaunchMode.externalApplication,
                                  );
                              }
                            },
                          ),
                          for (final mode in [
                            SelectionMode.translate,
                            if (EnvVar.enableAIFeature) SelectionMode.explain
                          ])
                            _actionItem(
                              icon: mode == SelectionMode.translate
                                  ? Icons.translate
                                  : Icons.menu_book_outlined,
                              label: mode == SelectionMode.translate
                                  ? l10n.selectionTranslate
                                  : l10n.selectionExplain,
                              active: _selectionMode == mode,
                              onTap: () => setState(() => _result(mode)),
                            ),
                          if (!widget.isOcr)
                            _actionItem(
                              icon: Icons.headphones,
                              label: l10n.contextMenuNarrate,
                              onTap: () async {
                                final cfi = widget.anchorCfi;
                                widget.onDismiss();
                                await widget.onNarrateFromHere(cfi);
                              },
                            ),
                          if (canAnnotate)
                            _actionItem(
                              icon: EvaIcons.edit_2_outline,
                              label: l10n.pdfWriteAnnotation,
                              onTap: _openEditor,
                            ),
                          _actionItem(
                            icon: EvaIcons.share_outline,
                            label: l10n.contextMenuShare,
                            onTap: () {
                              final text = widget.selectedText;
                              widget.onDismiss();
                              ExcerptShareService.showShareExcerpt(
                                context: context,
                                bookTitle: widget.book.title,
                                author: widget.book.author,
                                excerpt: text,
                                chapter: widget.chapterTitle,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (canAnnotate) ...[
                    const SizedBox(height: 8),
                    Container(
                      decoration: decoration,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_noteId != null)
                              IconButton(
                                padding: const EdgeInsets.all(4),
                                constraints: const BoxConstraints(),
                                icon: _deleteConfirm
                                    ? const Icon(
                                        EvaIcons.close_circle,
                                        color: Colors.red,
                                        size: 20,
                                      )
                                    : const Icon(Icons.delete_outline,
                                        size: 20),
                                onPressed: _handleDelete,
                              ),
                            for (final type in notesType)
                              IconButton(
                                padding: const EdgeInsets.all(4),
                                constraints: const BoxConstraints(),
                                icon: Icon(
                                  type.icon,
                                  size: 20,
                                  color: _annoType == type.type
                                      ? Color(int.parse('0xFF$_annoColor'))
                                      : null,
                                ),
                                onPressed: () async {
                                  Prefs().annotationType = type.type;
                                  await _persistNote(type: type.type);
                                },
                              ),
                            for (final color in notesColors)
                              IconButton(
                                padding: const EdgeInsets.all(4),
                                constraints: const BoxConstraints(),
                                icon: Icon(
                                  Icons.circle,
                                  size: 22,
                                  color: Color(int.parse('0xAA$color')),
                                ),
                                onPressed: () async {
                                  Prefs().annotationColor = color;
                                  await _persistNote(color: color);
                                  if (mounted && _draft == null) {
                                    widget.onDismiss();
                                  }
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (widget.isCrossPageSelection) ...[
                    const SizedBox(height: 6),
                    Container(
                      decoration: decoration,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      child: Text(
                        l10n.pdfCrossPageHighlightUnsupported,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                  if (_selectionMode case final mode?) ...[
                    const SizedBox(height: 8),
                    Flexible(
                      child: Container(
                        constraints: const BoxConstraints(maxHeight: 360),
                        decoration: decoration,
                        child: TranslationMenu(
                          content: widget.selectedText,
                          contextText: widget.contextText,
                          mode: mode,
                          onCollapse: _collapse,
                        ),
                      ),
                    ),
                  ],
                  if (_showSearch) ...[
                    const SizedBox(height: 8),
                    Flexible(
                      child: SizedBox(
                        height: 280,
                        child: Column(
                          children: [
                            SearchMenu(
                              onCollapse: _collapse,
                              query: widget.selectedText,
                              decoration: decoration,
                              axis: Axis.horizontal,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (_draft != null && !_hasResult) ...[
                    const SizedBox(height: 8),
                    ReaderNoteMenu(
                      controller: _draft!,
                      original: _currentNote?.readerNote ?? '',
                      decoration: decoration,
                      onSave: _saveDraft,
                      saving: _saving,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _actionItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        decoration: active
            ? BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(8),
              )
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(fontSize: 11),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}
