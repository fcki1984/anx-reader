import 'package:anx_reader/service/ai/ai_routing.dart';
import 'dart:convert';
import 'package:anx_reader/service/ai/tools/current_notes_digest_tool.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/service/notes/export_notes.dart';
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/book_notes/book_notes_list.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/widgets/icon_and_text.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

class BookNotesPage extends ConsumerStatefulWidget {
  const BookNotesPage({
    super.key,
    required this.book,
    required this.numberOfNotes,
    required this.isMobile,
  });

  final Book book;
  final int numberOfNotes;
  final bool isMobile;

  @override
  ConsumerState<BookNotesPage> createState() => _BookNotesPageState();
}

class _BookNotesPageState extends ConsumerState<BookNotesPage> {
  Future<void> handleExportNotes(BuildContext context, Book book,
      {List<BookNote>? notes}) async {
    final posts = notes?.where((n) => n.isThought).toList() ?? [];
    final omitted = <BookNote>{};
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) {
        bool mergeChapters = Prefs().notesExportMergeChapters;
        return StatefulBuilder(
          builder: (context, setModalState) {
            return Consumer(
              builder: (context, ref, _) {
                final asyncState = ref.watch(bookNotesControllerProvider(book));
                return asyncState.when(
                  data: (state) {
                    final l = L10n.of(context);
                    final included =
                        notes?.where((n) => !omitted.contains(n)).toList();
                    final bool allowMerge =
                        state.exportSortMode.field == NotesSortField.cfi;
                    return SingleChildScrollView(
                      padding: const EdgeInsets.all(16.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _exportSortControls(
                            context,
                            ref,
                            state,
                            mergeChapters: mergeChapters,
                            onMergeChanged: (value) {
                              setModalState(() {
                                mergeChapters = value;
                              });
                              Prefs().notesExportMergeChapters = value;
                            },
                          ),
                          if (posts.length > 1)
                            ExpansionTile(
                              tilePadding: EdgeInsets.zero,
                              title: Text(
                                  '${l.notesExportPosts}  ${posts.length - omitted.length} / ${posts.length}'),
                              children: [
                                for (final post in posts)
                                  CheckboxListTile(
                                    contentPadding: EdgeInsets.zero,
                                    value: !omitted.contains(post),
                                    title:
                                        Text(post.readerNote ?? post.content),
                                    subtitle: Text([
                                      if (post.chapter.isNotEmpty) post.chapter,
                                      post.isAiThought
                                          ? l.thoughtAI
                                          : l.notesExportReader,
                                      if (!post.isAiThought &&
                                          post.replyTo != null)
                                        l.thoughtReply,
                                    ].join(' · ')),
                                    onChanged: included?.length == 1 &&
                                            !omitted.contains(post)
                                        ? null
                                        : (checked) => setModalState(() {
                                              if (checked == true) {
                                                omitted.remove(post);
                                              } else {
                                                omitted.add(post);
                                              }
                                            }),
                                  ),
                              ],
                            ),
                          const SizedBox(height: 20),
                          Wrap(
                            alignment: WrapAlignment.spaceEvenly,
                            spacing: 8,
                            children: [
                              _exportButton(
                                context,
                                ref,
                                book,
                                included,
                                ExportType.copy,
                                mergeChapters: allowMerge && mergeChapters,
                                icon: const Icon(Icons.copy),
                                label: L10n.of(context).commonCopy,
                              ),
                              _exportButton(
                                context,
                                ref,
                                book,
                                included,
                                ExportType.md,
                                mergeChapters: allowMerge && mergeChapters,
                                icon: const Icon(IonIcons.logo_markdown),
                                label: 'Markdown',
                              ),
                              _exportButton(
                                context,
                                ref,
                                book,
                                included,
                                ExportType.txt,
                                mergeChapters: allowMerge && mergeChapters,
                                icon: const Icon(Icons.text_snippet),
                                label: 'TXT',
                              ),
                              _exportButton(
                                context,
                                ref,
                                book,
                                included,
                                ExportType.csv,
                                mergeChapters: false,
                                icon: const Icon(Icons.table_chart),
                                label: 'CSV',
                              ),
                              _exportButton(
                                context,
                                ref,
                                book,
                                included,
                                ExportType.json,
                                mergeChapters: false,
                                icon: const Icon(Icons.data_object),
                                label: 'JSON',
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(
                            L10n.of(context).notesJsonExportHint,
                            style: Theme.of(context).textTheme.bodySmall,
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    );
                  },
                  loading: () => const SizedBox(
                    height: 120,
                    child: Center(child: CircularProgressIndicator()),
                  ),
                  error: (error, stack) => Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Text('Error: $error'),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _exportSortControls(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state, {
    required bool mergeChapters,
    required ValueChanged<bool> onMergeChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          L10n.of(context).notesPageExport,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 10),
        Wrap(
          runSpacing: 4,
          children: [
            _exportSortButton(
              context: context,
              label: L10n.of(context).notesPageSortTime,
              field: NotesSortField.createdTime,
              current: state.exportSortMode,
              onPressed: () {
                if (state.exportSortMode.field == NotesSortField.createdTime) {
                  ref
                      .read(bookNotesControllerProvider(widget.book).notifier)
                      .toggleExportSortDirection();
                } else {
                  ref
                      .read(bookNotesControllerProvider(widget.book).notifier)
                      .setExportSortField(NotesSortField.createdTime);
                }
              },
            ),
            _exportSortButton(
              context: context,
              label: L10n.of(context).notesPageSortChapter,
              field: NotesSortField.cfi,
              current: state.exportSortMode,
              onPressed: () {
                if (state.exportSortMode.field == NotesSortField.cfi) {
                  ref
                      .read(bookNotesControllerProvider(widget.book).notifier)
                      .toggleExportSortDirection();
                } else {
                  ref
                      .read(bookNotesControllerProvider(widget.book).notifier)
                      .setExportSortField(NotesSortField.cfi);
                }
              },
            ),
          ],
        ),
        if (state.exportSortMode.field == NotesSortField.cfi)
          Padding(
            padding: const EdgeInsets.only(top: 12.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        L10n.of(context).notesExportMergeChapters,
                        style: Theme.of(context).textTheme.bodyLarge,
                      ),
                    ),
                    Switch(
                      value: mergeChapters,
                      onChanged: onMergeChanged,
                    ),
                  ],
                ),
                Text(
                  L10n.of(context).notesExportMergeChaptersDescription,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _exportSortButton({
    required BuildContext context,
    required String label,
    required NotesSortField field,
    required NotesSortMode current,
    required VoidCallback onPressed,
  }) {
    final isActive = current.field == field;

    final buttonChild = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label),
        if (isActive)
          Icon(
            current.direction == SortDirection.asc
                ? EvaIcons.arrow_up
                : EvaIcons.arrow_down,
          ),
      ],
    );

    return Padding(
        padding: const EdgeInsets.only(right: 8.0),
        child: isActive
            ? FilledButton(onPressed: onPressed, child: buttonChild)
            : OutlinedButton(onPressed: onPressed, child: buttonChild));
  }

  Widget _exportButton(
    BuildContext context,
    WidgetRef ref,
    Book book,
    List<BookNote>? notes,
    ExportType type, {
    required bool mergeChapters,
    required Widget icon,
    required String label,
  }) {
    return IconAndText(
      icon: icon,
      text: label,
      onTap: () {
        final controller = ref.read(bookNotesControllerProvider(book).notifier);
        final sorted = controller.notesForExport(
          selectedOnly: false,
          custom: notes,
        );
        Navigator.pop(context);
        exportNotes(
          book,
          sorted,
          type,
          mergeChapterHeadings: mergeChapters,
        );
      },
    );
  }

  Future<void> _openAiNotesDigestSheet(BuildContext context, Book book) async {
    final l10n = L10n.of(context);
    final controller = ref.read(bookNotesControllerProvider(book).notifier);
    final enabled = Prefs().enabledAiToolIds;
    if (!enabled.contains('current_notes_digest') ||
        !enabled.contains('notes_search')) {
      AnxToast.show(l10n.aiNotesDigestAccess);
      return;
    }
    final notes = controller
        .notesForExport(selectedOnly: false)
        .where((n) => !n.isThought)
        .toList();
    if (notes.isEmpty) {
      AnxToast.show(l10n.aiNotesDigestEmpty);
      return;
    }
    final material = CurrentNotesDigestTool.formatNotes(book.id, notes);
    final used = material.remove('used') as int;
    material.remove('instructions');
    final block = jsonEncode(material);

    void launchDigestChat(String promptText, AiScenario scenario) {
      Navigator.of(context).pop();
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => Container(
          height: MediaQuery.of(ctx).size.height * 0.86,
          decoration: BoxDecoration(
            color: Theme.of(ctx).colorScheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          ),
          child: AiChatStream(
            bookId: book.id,
            bookTitle: book.title,
            initialTask: scenario,
            readerBook: book,
            initialMessage: promptText,
            initialQuoteContext: AiReadingQuoteContext(
              bookId: book.id,
              bookTitle: book.title,
            ),
            sendImmediate: true,
          ),
        ),
      );
    }

    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.aiNotesDigestTitle,
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
              Text(l10n.aiNotesUsed(used, notes.length)),
              const SizedBox(height: 12),
              ListTile(
                leading: const Icon(Icons.summarize_outlined),
                title: Text(l10n.aiNotesDigestSummary),
                onTap: () {
                  final prompt =
                      '${generatePromptNotesDigest().buildString()}\n\n$block';
                  launchDigestChat(prompt, AiScenario.notesDigest);
                },
              ),
              ListTile(
                leading: const Icon(Icons.account_tree_outlined),
                title: Text(l10n.aiNotesDigestMindmap),
                onTap: () {
                  final prompt =
                      '${generatePromptMindmap().buildString()}\n\nBuild the mind map based on my book notes below:\n\n$block';
                  launchDigestChat(prompt, AiScenario.mindmap);
                },
              ),
              ListTile(
                leading: const Icon(Icons.style_outlined),
                title: Text(l10n.aiNotesDigestFlashcards),
                onTap: () {
                  final prompt =
                      '${generatePromptStudyCards().buildString()}\n\nCreate the flashcards based on my book notes below:\n\n$block';
                  launchDigestChat(prompt, AiScenario.cards);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _action(String action) async {
    final book = widget.book;
    switch (action) {
      case 'detail':
        await Navigator.push(
            context, MaterialPageRoute(builder: (_) => BookDetail(book: book)));
      case 'digest':
        await _openAiNotesDigestSheet(context, book);
      case 'export':
        await handleExportNotes(context, book);
      case 'import':
        final count = await importNotesJsonForBook(context, book);
        if (count != null && count > 0 && mounted) {
          await ref.read(bookNotesControllerProvider(book).notifier).refresh();
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final items = <String, (IconData, String)>{
      'detail': (Icons.info_outline, t.notesPageDetail),
      if (EnvVar.enableAIFeature)
        'digest': (Icons.auto_awesome_outlined, t.aiNotesDigestAction),
      'export': (Icons.ios_share, t.notesPageExport),
      'import': (Icons.file_download_outlined, t.notesJsonImport),
    };
    final layouts = {
      NoteLayout.cards: (Icons.view_agenda_outlined, t.notesCard),
      NoteLayout.compact: (Icons.view_list_outlined, t.notesCompact),
      NoteLayout.journal: (Icons.auto_stories_outlined, t.notesJournal),
    };
    return Scaffold(
      body: SafeArea(
          top: widget.isMobile,
          bottom: false,
          child: ListenableBuilder(
              listenable: Prefs(),
              builder: (context, _) {
                final layout = Prefs().noteLayout;
                return Column(children: [
                  Padding(
                      padding: EdgeInsets.fromLTRB(
                          widget.isMobile ? 0 : 14, 10, 4, 10),
                      child: Row(children: [
                        if (widget.isMobile) const BackButton(),
                        if (MediaQuery.sizeOf(context).width > 345) ...[
                          BookCover(
                              book: book, width: 44, height: 64, radius: 5),
                          const SizedBox(width: 12),
                        ],
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              Text(book.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleLarge
                                      ?.copyWith(fontWeight: FontWeight.w600)),
                              if (book.author.isNotEmpty)
                                Text(book.author,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                        color: theme
                                            .colorScheme.onSurfaceVariant)),
                            ])),
                        PopupMenuButton<NoteLayout>(
                            tooltip: t.notesLayout,
                            icon: Icon(layouts[layout]!.$1),
                            initialValue: layout,
                            onSelected: (v) => Prefs().noteLayout = v,
                            itemBuilder: (_) => [
                                  for (final entry in layouts.entries)
                                    CheckedPopupMenuItem(
                                        value: entry.key,
                                        checked: entry.key == layout,
                                        child: Text(entry.value.$2))
                                ]),
                        PopupMenuButton<String>(
                            tooltip: t.more,
                            icon: const Icon(Icons.more_horiz),
                            onSelected: _action,
                            itemBuilder: (_) => [
                                  for (final entry in items.entries)
                                    PopupMenuItem(
                                        value: entry.key,
                                        child: Row(children: [
                                          Icon(entry.value.$1, size: 20),
                                          const SizedBox(width: 12),
                                          Flexible(child: Text(entry.value.$2)),
                                        ]))
                                ]),
                      ])),
                  const Divider(height: 1),
                  Expanded(
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: BookNotesList(
                              book: book,
                              reading: false,
                              layout: layout,
                              exportNotes: handleExportNotes))),
                ]);
              })),
    );
  }
}
