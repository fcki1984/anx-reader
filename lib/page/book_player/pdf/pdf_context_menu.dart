import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/search_display_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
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
    required this.viewportSize,
    this.existingNoteId,
    this.contextText,
    this.allowCopy = true,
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
  final Size viewportSize;
  final int? existingNoteId;
  final String? contextText;
  final bool allowCopy;
  final bool isCrossPageSelection;
  final ValueChanged<BookNote> onNoteSaved;
  final ValueChanged<BookNote> onNoteDeleted;
  final ValueChanged<String> onAskAi;
  final Future<void> Function(String anchorCfi) onNarrateFromHere;
  final VoidCallback onDismiss;

  @override
  State<PdfContextMenuOverlay> createState() => _PdfContextMenuOverlayState();
}

class _PdfContextMenuOverlayState extends State<PdfContextMenuOverlay> {
  final GlobalKey<ReaderNoteMenuState> _noteMenuKey =
      GlobalKey<ReaderNoteMenuState>();

  BookNote? _currentNote;
  int? _noteId;
  late String _annoType;
  late String _annoColor;
  bool _deleteConfirm = false;
  bool _showTranslation = false;
  bool _showSearch = false;
  bool _showNoteEditor = false;

  @override
  void initState() {
    super.initState();
    _annoType = Prefs().annotationType;
    _annoColor = Prefs().annotationColor;
    _noteId = widget.existingNoteId;
    _showTranslation =
        widget.existingNoteId == null && Prefs().autoTranslateSelection;
    _initNote();
  }

  Future<void> _initNote() async {
    if (widget.existingNoteId != null) {
      try {
        final note = await bookNoteDao.selectBookNoteById(widget.existingNoteId!);
        if (!mounted) return;
        setState(() {
          _currentNote = note;
          _noteId = note.id;
          _annoType = note.type;
          _annoColor = note.color;
          if (note.readerNote != null && note.readerNote!.isNotEmpty) {
            _showNoteEditor = true;
          }
        });
      } catch (_) {}
      return;
    }

    if (Prefs().autoMarkSelection &&
        widget.anchorCfi.isNotEmpty &&
        !widget.isCrossPageSelection) {
      await _persistNote(color: _annoColor, type: _annoType);
    }
  }

  Future<BookNote> _persistNote({String? color, String? type}) async {
    final now = DateTime.now();
    final resolvedType = type ?? _currentNote?.type ?? _annoType;
    final resolvedColor = color ?? _currentNote?.color ?? _annoColor;

    final note = BookNote(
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

    final id = await bookNoteDao.save(note);
    note.setId(id);
    widget.onNoteSaved(note);

    if (mounted) {
      setState(() {
        _currentNote = note;
        _noteId = id;
        _annoType = resolvedType;
        _annoColor = resolvedColor;
      });
    } else {
      _currentNote = note;
      _noteId = id;
    }
    return note;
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
    final keyboardInset = MediaQuery.of(context).viewInsets.bottom;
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

    final double maxWidth =
        math.min(360.0, math.max(200.0, widget.viewportSize.width - 24));
    final double availHeight =
        math.max(180.0, widget.viewportSize.height - keyboardInset - 32);
    final double left = (widget.anchorPoint.dx - maxWidth / 2)
        .clamp(12.0, math.max(12.0, widget.viewportSize.width - maxWidth - 12));

    // Prefer placing above the selection unless near the top edge.
    final bool placeBelow = widget.anchorPoint.dy < 220;
    final double top = placeBelow
        ? (widget.anchorPoint.dy + 16)
            .clamp(16.0, math.max(16.0, availHeight - 160))
        : (widget.anchorPoint.dy - 140)
            .clamp(16.0, math.max(16.0, availHeight - 160));

    final bool canAnnotate =
        widget.anchorCfi.isNotEmpty && !widget.isCrossPageSelection;

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: widget.onDismiss,
          ),
        ),
        Positioned(
          left: left,
          top: top,
          child: Material(
            color: Colors.transparent,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxWidth,
                maxHeight: math.min(480.0, availHeight),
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
                          _actionItem(
                            icon: EvaIcons.globe,
                            label: l10n.contextMenuSearch,
                            onTap: () {
                              final mode = Prefs().searchDisplayMode;
                              final engine = Prefs().selectedSearchEngine;
                              final url = engine.buildUrl(widget.selectedText);
                              switch (mode) {
                                case SearchDisplayMode.popup:
                                  setState(() {
                                    _showSearch = !_showSearch;
                                    if (_showSearch) {
                                      _showTranslation = false;
                                      _showNoteEditor = false;
                                    }
                                  });
                                case SearchDisplayMode.fullScreen:
                                  widget.onDismiss();
                                  launchUrl(
                                    Uri.parse(url),
                                    mode: LaunchMode.inAppWebView,
                                  );
                                case SearchDisplayMode.external:
                                  widget.onDismiss();
                                  launchUrl(
                                    Uri.parse(url),
                                    mode: LaunchMode.externalApplication,
                                  );
                              }
                            },
                          ),
                          _actionItem(
                            icon: Icons.translate,
                            label: l10n.contextMenuTranslate,
                            onTap: () {
                              setState(() {
                                _showTranslation = !_showTranslation;
                                if (_showTranslation) {
                                  _showSearch = false;
                                  _showNoteEditor = false;
                                }
                              });
                            },
                          ),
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
                              label: l10n.contextMenuWriteIdea,
                              onTap: () async {
                                final saved = await _persistNote();
                                if (!mounted) return;
                                setState(() {
                                  _showNoteEditor = true;
                                  _showTranslation = false;
                                  _showSearch = false;
                                });
                                WidgetsBinding.instance.addPostFrameCallback(
                                  (_) => _noteMenuKey.currentState
                                      ?.showNoteDialog(saved.id!),
                                );
                              },
                            ),
                          if (EnvVar.enableAIFeature)
                            _actionItem(
                              icon: EvaIcons.message_circle_outline,
                              label: l10n.navBarAI,
                              onTap: () {
                                final text = widget.selectedText;
                                widget.onDismiss();
                                widget.onAskAi(text);
                              },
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
                                    : const Icon(Icons.delete_outline, size: 20),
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
                                  if (mounted && !_showNoteEditor) {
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
                  if (_showTranslation) ...[
                    const SizedBox(height: 8),
                    Flexible(
                      child: SizedBox(
                        height: 240,
                        child: Column(
                          children: [
                            TranslationMenu(
                              content: widget.selectedText,
                              contextText: widget.contextText,
                              decoration: decoration,
                              axis: Axis.horizontal,
                            ),
                          ],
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
                              query: widget.selectedText,
                              decoration: decoration,
                              axis: Axis.horizontal,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (_showNoteEditor && _noteId != null) ...[
                    const SizedBox(height: 8),
                    ReaderNoteMenu(
                      key: _noteMenuKey,
                      noteId: _noteId,
                      decoration: decoration,
                      axis: Axis.horizontal,
                      onVisibilityChange: (_) {},
                      onSizeChanged: () {},
                      onSaved: widget.onDismiss,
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
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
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
