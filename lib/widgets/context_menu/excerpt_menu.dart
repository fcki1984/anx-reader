import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/search_display_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:url_launcher/url_launcher.dart';

class ExcerptMenu extends StatefulWidget {
  final String annoCfi;
  final String annoContent;
  final int? id;
  final Function() onClose;
  final bool footnote;
  final SelectionMode? mode;
  final ValueChanged<SelectionMode> toggleTranslationMenu;
  final VoidCallback openCompanion;
  final ReadingSelection? selection;
  final ValueChanged<ReadingSelection> onRangeChanged;
  final void Function({bool? show, String? query}) toggleSearchMenu;
  final VoidCallback? Function()? followUp;
  final bool showRanges;

  const ExcerptMenu({
    super.key,
    required this.annoCfi,
    required this.annoContent,
    this.id,
    required this.onClose,
    required this.footnote,
    this.mode,
    required this.toggleTranslationMenu,
    required this.openCompanion,
    required this.selection,
    required this.onRangeChanged,
    required this.toggleSearchMenu,
    this.followUp,
    this.showRanges = true,
  });

  @override
  ExcerptMenuState createState() => ExcerptMenuState();
}

class ExcerptMenuState extends State<ExcerptMenu> {
  bool deleteConfirm = false;
  bool adjusting = false;
  int? noteId;
  BookNote? _currentNote;
  late String annoType;
  late String annoColor;

  @override
  initState() {
    super.initState();
    annoType = Prefs().annotationType;
    annoColor = Prefs().annotationColor;
    _initializeExistingNote();
  }

  Future<void> _initializeExistingNote() async {
    final existingId = widget.id;
    if (existingId == null) {
      return;
    }

    try {
      final note = await bookNoteDao.selectBookNoteById(existingId);
      if (!mounted) {
        return;
      }
      setState(() {
        _currentNote = note;
        noteId = note.id;
        annoType = note.type;
        annoColor = note.color;
      });
    } catch (_) {
      // When the note cannot be loaded we keep the defaults from Prefs.
    }
  }

  Future<BookNote?> _fetchLatestNote() async {
    final existingId = noteId ?? widget.id;
    if (existingId == null) {
      return null;
    }

    try {
      return await bookNoteDao.selectBookNoteById(existingId);
    } catch (_) {
      return null;
    }
  }

  Future<BookNote> _persistNote(
      {String? color, String? type, String? content}) async {
    final existingNote = await _fetchLatestNote() ?? _currentNote;
    final now = DateTime.now();

    final resolvedContent = (content ?? widget.annoContent).trim().isNotEmpty
        ? (content ?? widget.annoContent)
        : (existingNote?.content ?? widget.annoContent);
    final resolvedType = type ?? existingNote?.type ?? annoType;
    final resolvedColor = color ?? existingNote?.color ?? annoColor;

    final BookNote bookNote = BookNote(
      id: existingNote?.id ?? widget.id,
      bookId:
          existingNote?.bookId ?? epubPlayerKey.currentState!.widget.book.id,
      content: resolvedContent,
      cfi: existingNote?.cfi ?? widget.annoCfi,
      chapter:
          existingNote?.chapter ?? epubPlayerKey.currentState!.chapterTitle,
      type: resolvedType,
      color: resolvedColor,
      readerNote: existingNote?.readerNote,
      createTime: existingNote?.createTime ?? now,
      updateTime: now,
    );

    final id = await bookNoteDao.save(bookNote);
    bookNote.setId(id);

    if (mounted) {
      setState(() {
        _currentNote = bookNote;
        noteId = id;
        annoType = resolvedType;
        annoColor = resolvedColor;
      });
    } else {
      _currentNote = bookNote;
      noteId = id;
      annoType = resolvedType;
      annoColor = resolvedColor;
    }

    return bookNote;
  }

  Icon deleteIcon() {
    return deleteConfirm
        ? const Icon(
            EvaIcons.close_circle,
            color: Colors.red,
          )
        : const Icon(Icons.delete);
  }

  Future<void> deleteHandler() async {
    if (deleteConfirm) {
      if (widget.id != null) {
        final player = epubPlayerKey.currentState;
        if (player == null) return;
        try {
          await bookNoteDao.removeEpubMark(
              player.book.id, widget.id!, widget.annoCfi);
        } catch (_) {
          if (mounted) {
            AnxToast.show(L10n.of(context).inlineCompanionSaveFailed);
          }
          return;
        }
        if (!mounted || !player.mounted) return;
        player.removeAnnotation(widget.annoCfi);
      }
      widget.onClose();
    } else {
      setState(() {
        deleteConfirm = true;
      });
    }
  }

  Future<void> onColorSelected(String color, {bool close = true}) async {
    if (widget.id == null) Prefs().annotationColor = color;
    if (mounted) {
      setState(() {
        annoColor = color;
      });
    } else {
      annoColor = color;
    }
    final bookNote = await _persistNote(color: color);
    epubPlayerKey.currentState!.addAnnotation(bookNote);
    if (close) {
      widget.onClose();
    }
  }

  Future<void> onTypeSelected(String type) async {
    Prefs().annotationType = type;
    if (mounted) {
      setState(() {
        annoType = type;
      });
    } else {
      annoType = type;
    }
    final bookNote = await _persistNote(type: type);
    epubPlayerKey.currentState!.addAnnotation(bookNote);
  }

  Widget iconButton({required Icon icon, required Function() onPressed}) {
    return IconButton(
      padding: const EdgeInsets.all(2),
      constraints: const BoxConstraints(),
      style: const ButtonStyle(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: icon,
      onPressed: onPressed,
    );
  }

  Widget colorButton(String color) {
    return iconButton(
      icon: Icon(
        Icons.circle,
        color: Color(int.parse('0x88$color')),
      ),
      onPressed: () {
        onColorSelected(color);
      },
    );
  }

  Widget typeButton(String type, IconData icon) {
    return iconButton(
      icon: Icon(icon,
          color: annoType == type ? Color(int.parse('0xff$annoColor')) : null),
      onPressed: () {
        onTypeSelected(type);
      },
    );
  }

  void _more(String choice) {
    if (choice == 'follow') {
      widget.followUp?.call()?.call();
      return;
    }
    if (choice == 'share') {
      final player = epubPlayerKey.currentState;
      if (player == null) return;
      ExcerptShareService.showShareExcerpt(
        context: context,
        bookTitle: player.book.title,
        author: player.book.author,
        excerpt: widget.annoContent,
        chapter: player.chapterTitle,
      );
      widget.onClose();
      return;
    }
    final displayMode = Prefs().searchDisplayMode;
    final engine = Prefs().selectedSearchEngine;
    final query = widget.annoContent;

    switch (displayMode) {
      case SearchDisplayMode.popup:
        widget.toggleSearchMenu(show: true, query: query);
        break;
      case SearchDisplayMode.fullScreen:
        widget.onClose();
        launchUrl(
          Uri.parse(engine.buildUrl(query)),
          mode: LaunchMode.inAppWebView,
        );
        break;
      case SearchDisplayMode.external:
        widget.onClose();
        launchUrl(
          Uri.parse(engine.buildUrl(query)),
          mode: LaunchMode.externalApplication,
        );
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final l = L10n.of(context);
    final labels = Prefs().showActionLabels;
    Widget item(IconData icon, String label,
        {bool active = false, VoidCallback? onTap}) {
      final foreground = active ? colors.onPrimary : colors.onSurface;
      return Semantics(
          selected: active,
          button: true,
          child: Tooltip(
              message: label,
              excludeFromSemantics: labels,
              child: Material(
                color: active ? colors.primary : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(12),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    padding:
                        const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(icon, size: 22, color: foreground),
                          if (labels) ...[
                            const SizedBox(height: 3),
                            FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(label,
                                    maxLines: 1,
                                    style: TextStyle(
                                        fontSize: 13,
                                        height: 1.25,
                                        color: foreground,
                                        fontWeight: active
                                            ? FontWeight.w600
                                            : FontWeight.w500))),
                          ],
                        ]),
                  ),
                ),
              )));
    }

    final actions = [
      item(Icons.copy_outlined, l.contextMenuCopy, onTap: () {
        Clipboard.setData(ClipboardData(text: widget.annoContent));
        AnxToast.show(l.notesPageCopied);
        widget.onClose();
      }),
      if (!widget.footnote && widget.annoCfi.trim().isNotEmpty)
        item(Icons.edit_note_rounded, l.thoughtWrite, onTap: () {
          final player = epubPlayerKey.currentState;
          player?.removeOverlay();
          player?.openThoughts(widget.annoCfi, widget.annoContent,
              write: true, selection: widget.selection);
        }),
      item(Icons.translate, l.selectionTranslate,
          active: widget.mode == SelectionMode.translate,
          onTap: () => widget.toggleTranslationMenu(SelectionMode.translate)),
      if (EnvVar.enableAIFeature) ...[
        item(Icons.menu_book_outlined, l.selectionExplain,
            active: widget.mode == SelectionMode.explain,
            onTap: () => widget.toggleTranslationMenu(SelectionMode.explain)),
        item(Icons.chat_bubble_outline, l.navBarAI,
            onTap: widget.openCompanion),
      ],
      if (widget.selection != null)
        item(Icons.border_color_outlined, l.selectionMark, onTap: () async {
          if (adjusting) return;
          setState(() => adjusting = true);
          try {
            await onColorSelected(annoColor);
          } catch (_) {
            if (mounted) AnxToast.show(l.inlineCompanionSaveFailed);
          } finally {
            if (mounted) setState(() => adjusting = false);
          }
        }),
      PopupMenuButton<String>(
        key: const ValueKey('selection-more'),
        tooltip: l.more,
        padding: EdgeInsets.zero,
        position: PopupMenuPosition.under,
        onSelected: _more,
        itemBuilder: (_) => [
          if (EnvVar.enableAIFeature && widget.followUp?.call() != null)
            PopupMenuItem(value: 'follow', child: Text(l.selectionAskFollowUp)),
          PopupMenuItem(value: 'search', child: Text(l.contextMenuSearch)),
          PopupMenuItem(value: 'share', child: Text(l.contextMenuShare)),
        ],
        child: item(Icons.more_horiz, l.more),
      ),
    ];
    return IgnorePointer(
      ignoring: adjusting,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
            padding: const EdgeInsets.all(6),
            child: Row(children: [
              for (final action in actions) Expanded(child: action)
            ])),
        if (widget.showRanges &&
            !widget.footnote &&
            (widget.selection != null || widget.id != null)) ...[
          Divider(height: 1, color: colors.outlineVariant),
          ColoredBox(
              color: colors.surfaceContainerLow,
              child: SizedBox(
                  width: double.infinity,
                  child: Center(
                      child: widget.selection != null
                          ? SelectionScopeBar(
                              value: widget.selection!,
                              onBusy: (value) =>
                                  setState(() => adjusting = value),
                              onChanged: widget.onRangeChanged)
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.all(4),
                              child: Row(children: [
                                iconButton(
                                    onPressed: deleteHandler,
                                    icon: deleteIcon()),
                                for (final type in notesType)
                                  typeButton(type.type, type.icon),
                                for (final color in notesColors)
                                  colorButton(color),
                              ]))))),
        ],
      ]),
    );
  }
}
