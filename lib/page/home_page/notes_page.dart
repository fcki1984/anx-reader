import 'dart:async';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/notes_library.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/book_notes_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/pdf_region_note_thumbnail.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/tips/notes_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key, this.controller});
  final ScrollController? controller;
  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage> {
  final _search = TextEditingController();
  final _library = NotesLibrary();
  final _items = <LibraryNote>[];
  late final StreamSubscription<int> _changes;
  Timer? _timer;
  bool _books = false,
      _byTitle = false,
      _more = true,
      _loading = false,
      _failed = false;
  NotesContentFilter _filter = NotesContentFilter.all;
  int _revision = 0;
  LibraryNote? _selected;

  @override
  void initState() {
    super.initState();
    _changes = bookNoteDao.changesFor(null).listen((id) {
      if (_selected != null && (id == 0 || _selected!.book.id == id)) {
        ref.invalidate(bookNotesControllerProvider(_selected!.book));
      }
      _refresh(keepPosition: true, delay: 100);
    });
    _refresh();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _changes.cancel();
    _search.dispose();
    super.dispose();
  }

  void _refresh({int delay = 0, bool keepPosition = false}) {
    _timer?.cancel();
    final rev = ++_revision;
    _failed = false;
    _loading = true;
    if (!keepPosition) {
      _items.clear();
      _selected = null;
    }
    _timer =
        Timer(Duration(milliseconds: delay), () => _load(rev, replace: true));
  }

  Future<void> _load(int revision, {bool replace = false}) async {
    if (!replace && _loading) return;
    _loading = true;
    final limit = replace && _items.length > NotesLibrary.pageSize
        ? _items.length
        : NotesLibrary.pageSize;
    try {
      final rows = await _library.page(
          query: _search.text,
          filter: _filter,
          byBook: _books,
          byTitle: _byTitle,
          offset: replace ? 0 : _items.length,
          limit: limit + 1);
      if (!mounted || revision != _revision) return;
      setState(() {
        _failed = _loading = false;
        _more = rows.length > limit;
        if (replace) _items.clear();
        _items.addAll(rows.take(limit));
        if (_books && replace) {
          _selected = _items
                  .where((x) => x.book.id == _selected?.book.id)
                  .firstOrNull ??
              _items.firstOrNull;
        }
      });
    } catch (e) {
      if (!mounted || revision != _revision) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
      bottom: false,
      child: LayoutBuilder(builder: (context, bounds) {
        final split = bounds.maxWidth >= 760 && _books;
        final current = _selected;
        final content = _list(context, split);
        if (!split)
          return Center(
              child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: content));
        return Row(children: [
          SizedBox(
              width: (bounds.maxWidth * .38).clamp(335, 440).toDouble(),
              child: content),
          const VerticalDivider(width: 1),
          Expanded(
              child: current == null
                  ? const SizedBox.shrink()
                  : BookNotesPage(
                      key: ValueKey(current.book.id),
                      book: current.book,
                      numberOfNotes: current.entries,
                      isMobile: false)),
        ]);
      }));

  Widget _list(BuildContext context, bool split) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
          padding: const EdgeInsets.fromLTRB(17, 8, 14, 10),
          child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(t.navBarNotes,
                    style: theme.textTheme.headlineSmall
                        ?.copyWith(fontWeight: FontWeight.w600)),
                SegmentedButton<bool>(
                    segments: [
                      ButtonSegment(value: false, label: Text(t.notesRecent)),
                      ButtonSegment(value: true, label: Text(t.notesByBook))
                    ],
                    showSelectedIcon: false,
                    selected: {_books},
                    onSelectionChanged: (v) => setState(() {
                          _books = v.first;
                          _refresh();
                        })),
              ])),
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 22),
                  hintText: t.notesQuery,
                  isDense: true,
                  filled: true,
                  fillColor: colors.surfaceContainerLowest,
                  enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide(color: colors.outlineVariant)),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16)),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: MaterialLocalizations.of(context)
                              .deleteButtonTooltip,
                          icon: const Icon(Icons.clear),
                          onPressed: () => setState(() {
                                _search.clear();
                                _refresh();
                              }))),
              onChanged: (_) => setState(() => _refresh(delay: 240)))),
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: NoteFilters(
              filter: _filter,
              onChange: (f) => setState(() {
                    _filter = f;
                    _refresh();
                  }),
              action: TextButton.icon(
                  icon: const Icon(Icons.sort, size: 18),
                  label: Text(_byTitle ? t.notesByName : t.notesLatest),
                  onPressed: () => setState(() {
                        _byTitle = !_byTitle;
                        _refresh();
                      })))),
      if (_filter != NotesContentFilter.comments)
        Padding(
          padding: const EdgeInsets.fromLTRB(17, 0, 14, 8),
          child: Text(t.notesLibraryBookmarkHint,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant)),
        ),
      Expanded(
          child: _items.isEmpty && !_loading && !_failed
              ? (_search.text.trim().isEmpty &&
                      _filter == NotesContentFilter.all
                  ? const SingleChildScrollView(child: NotesTips())
                  : Center(child: Text(t.notesNoMatch)))
              : ListView.builder(
                  key: const PageStorageKey('home-notes'),
                  controller: widget.controller,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(15, 0, 15, 106),
                  itemCount:
                      _items.length + (_more || _loading || _failed ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index == _items.length) {
                      if (_failed)
                        return Center(
                            child: TextButton(
                                onPressed: () => setState(
                                    () => _refresh(keepPosition: true)),
                                child: Text(t.commonRetry)));
                      if (!_loading) {
                        final rev = _revision;
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted &&
                              rev == _revision &&
                              !_failed &&
                              _more &&
                              _items.length == index) _load(rev);
                        });
                      }
                      return const Center(
                          child: Padding(
                              padding: EdgeInsets.all(14),
                              child: CircularProgressIndicator()));
                    }
                    final row = _items[index];
                    if (_books) return _book(row, split);
                    final day = row.latest.toLocal();
                    final header = !_byTitle &&
                        (index == 0 ||
                            !DateUtils.isSameDay(
                                day, _items[index - 1].latest.toLocal()));
                    final today = DateTime.now();
                    final label = DateUtils.isSameDay(today, day)
                        ? t.notesToday
                        : DateUtils.isSameDay(
                                DateTime(
                                    today.year, today.month, today.day - 1),
                                day)
                            ? t.notesYesterday
                            : DateFormat.yMMMd(Localizations.localeOf(context)
                                    .toLanguageTag())
                                .format(day);
                    final post = row.post!;
                    void source() => pushToReadingPage(ref, context, row.book,
                        cfi: post.cfi);
                    final region = row.book.isPdf
                        ? PdfLocator.decodeRegionAnchor(post.cfi)
                        : null;
                    return Column(children: [
                      if (header)
                        Padding(
                            padding: const EdgeInsets.only(top: 6, bottom: 9),
                            child: Row(children: [
                              Text(label,
                                  style: theme.textTheme.labelMedium?.copyWith(
                                      color: colors.onSurfaceVariant)),
                              const SizedBox(width: 12),
                              const Expanded(child: Divider())
                            ])),
                      BookNoteTile(
                          key: ValueKey(post.id),
                          note: post,
                          bookTitle: row.book.title,
                          activity: row.latest,
                          posts: post.isThought ? row.entries : null,
                          preview: region == null
                              ? null
                              : PdfRegionNoteThumbnail(
                                  book: row.book,
                                  region: region,
                                  accentColor: colors.primary),
                          onBook: () => _openBook(row),
                          onSource: post.isThought ? source : null,
                          onTap: post.isThought
                              ? () => openNoteDiscussion(
                                  context, row.book, post,
                                  reveal: true)
                              : source),
                    ]);
                  })),
    ]);
  }

  void _openBook(LibraryNote row) {
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => BookNotesPage(
            book: row.book, numberOfNotes: row.entries, isMobile: true)));
  }

  Widget _book(LibraryNote row, bool split) {
    final theme = Theme.of(context);
    final selected = split && _selected?.book.id == row.book.id;
    return Material(
        color:
            selected ? theme.colorScheme.primaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
            onTap: () =>
                split ? setState(() => _selected = row) : _openBook(row),
            borderRadius: BorderRadius.circular(14),
            child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
                child: Row(children: [
                  BookCover(book: row.book, width: 49, height: 71, radius: 5),
                  const SizedBox(width: 13),
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text(row.book.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w600)),
                        if (row.book.author.isNotEmpty)
                          Text(row.book.author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall),
                        const SizedBox(height: 4),
                        Text(
                            L10n.of(context)
                                .notesCountBreakdown(row.marks, row.thoughts),
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: theme.colorScheme.primary)),
                      ])),
                  const Icon(Icons.chevron_right, size: 19),
                ]))));
  }
}
