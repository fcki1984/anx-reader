import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/enums/search_display_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
  final EpubPlayerState? owner;
  final bool expanded;
  final ValueChanged<bool> onExpand;

  const ExcerptMenu({
    super.key,
    required this.owner,
    required this.expanded,
    required this.onExpand,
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
      bookId: existingNote?.bookId ?? widget.owner!.widget.book.id,
      content: resolvedContent,
      cfi: existingNote?.cfi ?? widget.annoCfi,
      chapter: existingNote?.chapter ?? widget.owner!.chapterTitle,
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
        ? Icon(
            Icons.cancel_outlined,
            color: Theme.of(context).colorScheme.error,
          )
        : const Icon(Icons.delete_outline);
  }

  Future<void> deleteHandler() async {
    if (deleteConfirm) {
      if (widget.id != null) {
        final player = widget.owner;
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
        player.removeAnnotation(widget.annoCfi, id: widget.id);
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
    if (!mounted || widget.owner?.mounted != true) return;
    widget.owner!.addAnnotation(bookNote);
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
    if (!mounted || widget.owner?.mounted != true) return;
    widget.owner!.addAnnotation(bookNote);
  }

  Widget iconButton({required Icon icon, required Function() onPressed}) {
    return IconButton(
      iconSize: AnxUi.toolbarIcon,
      constraints: const BoxConstraints.tightFor(
          width: kMinInteractiveDimension, height: kMinInteractiveDimension),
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
    widget.onExpand(false);
    if (choice == 'reference' || choice == 'cleanup') {
      final player = widget.owner;
      if (player == null) return;
      final text = widget.annoContent;
      if (choice == 'reference') {
        stageNoteReference(
            player.context,
            player.book,
            AiReadingQuoteContext(
                selectedText: text,
                bookId: player.book.id,
                bookTitle: player.book.title,
                chapterTitle: player.chapterTitle,
                cfi: widget.annoCfi));
      }
      widget.onClose();
      if (choice == 'cleanup') player.editReplacements(selection: text);
      return;
    }
    if (choice == 'follow') {
      widget.followUp?.call()?.call();
      return;
    }
    if (choice == 'share') {
      final player = widget.owner;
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
          label: labels ? null : label,
          button: true,
          child: Tooltip(
              message: label,
              excludeFromSemantics: true,
              child: Material(
                color: active ? colors.primary : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(12),
                  child: Container(
                    constraints: const BoxConstraints(
                        minHeight: kMinInteractiveDimension),
                    padding:
                        const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(icon,
                              size: AnxUi.toolbarIcon, color: foreground),
                          if (labels) ...[
                            const SizedBox(height: 3),
                            FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(label,
                                    maxLines: 1,
                                    style: TextStyle(
                                        fontSize: 14,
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
          final player = widget.owner;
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
        if (widget.owner?.widget.reference != true)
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
      KeyedSubtree(
          key: const ValueKey('selection-more'),
          child: item(Icons.more_horiz, l.more,
              active: widget.expanded,
              onTap: () => widget.onExpand(!widget.expanded))),
    ];
    return IgnorePointer(
      ignoring: adjusting,
      child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
                padding: const EdgeInsets.all(6),
                child: LayoutBuilder(builder: (_, constraints) {
                  final width = constraints.maxWidth;
                  final slots = (width / kMinInteractiveDimension)
                      .floor()
                      .clamp(1, actions.length);
                  // Balance two rows on compact phones instead of squeezing
                  // seven independent touch targets into 280 logical pixels.
                  final rows = (actions.length / slots).ceil();
                  final columns = (actions.length / rows).ceil();
                  return Wrap(alignment: WrapAlignment.center, children: [
                    for (final action in actions)
                      SizedBox(width: width / columns, child: action),
                  ]);
                })),
            if (widget.expanded ||
                (widget.showRanges &&
                    !widget.footnote &&
                    (widget.selection != null || widget.id != null))) ...[
              Divider(height: 1, color: colors.outlineVariant),
              Material(
                  key: ValueKey(widget.expanded
                      ? 'selection-extra-actions'
                      : 'selection-range-actions'),
                  color: colors.surfaceContainerLow,
                  child: widget.expanded
                      ? Wrap(alignment: WrapAlignment.spaceEvenly, children: [
                          for (final (id, icon, label) in [
                            ('search', Icons.search, l.contextMenuSearch),
                            ('share', Icons.ios_share, l.contextMenuShare),
                            if (!widget.footnote &&
                                widget.owner != null &&
                                widget.annoCfi.trim().isNotEmpty)
                              (
                                'reference',
                                Icons.format_quote_outlined,
                                l.noteReferenceStage
                              ),
                            if (!widget.footnote &&
                                widget.owner?.book.filePath
                                        .toLowerCase()
                                        .endsWith('.epub') ==
                                    true)
                              (
                                'cleanup',
                                Icons.find_replace_outlined,
                                l.cleanupTitle
                              ),
                            if (widget.owner?.widget.reference != true &&
                                EnvVar.enableAIFeature &&
                                widget.followUp?.call() != null)
                              (
                                'follow',
                                Icons.chat_bubble_outline,
                                l.selectionAskFollowUp
                              ),
                          ])
                            SelectionAction(
                              onPressed: () => _more(id),
                              icon: icon,
                              label: label,
                            ),
                        ])
                      : SizedBox(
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
