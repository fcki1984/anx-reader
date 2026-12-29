import 'package:anx_reader/dao/search_repository.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/search_note_group.dart';
import 'package:anx_reader/models/search_result_data.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/search.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/service/book_index/cloud_library_search.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'cloud_library_results.dart';
import 'library_results.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key, this.comics = false});

  final bool comics;

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage>
    with TickerProviderStateMixin {
  TabController? _tabs;
  final _canSubmit = ValueNotifier(false);
  LibrarySearchScope _displayScope = LibrarySearchScope.all;
  String _displayQuery = '';
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  Timer? _debounce;
  bool _fullText = false;
  bool _semantic = false;
  LibrarySearch? _job;
  bool _cloud =
      LibraryWorkspace.cloud && SyncClientFactory.isCurrentClientReady;
  bool _cloudSemantic = false;
  CloudLibrarySearch? _cloudJob;

  void _cancelSearch() {
    _debounce?.cancel();
    _job?.stop();
    _job = null;
    _cloudJob?.stop();
    _cloudJob = null;
  }

  void _submit() {
    _cancelSearch();
    _focusNode.unfocus();
    if (!_fullText) {
      ref.read(searchQueryProvider.notifier).state = _controller.text;
      return;
    }
    if (_controller.text.trim().isEmpty) return;
    if (_cloud) {
      final job =
          CloudLibrarySearch(_controller.text.trim(), semantic: _cloudSemantic);
      setState(() => _cloudJob = job);
      job.run(() {
        if (mounted && _cloudJob == job) setState(() {});
      });
      return;
    }
    final job = LibrarySearch(_controller.text, semantic: _semantic);
    setState(() => _job = job);
    job.run(() {
      if (mounted && _job == job) setState(() {});
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.comics) return;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : kTabScrollDuration;
    if (_tabs?.animationDuration == duration) return;
    _tabs?.dispose();
    _tabs = TabController(
      length: 2,
      vsync: this,
      animationDuration: duration,
      initialIndex: _fullText ? 1 : 0,
    )..addListener(_switch);
  }

  void _switch() {
    final tab = _tabs!.index;
    if (_fullText == (tab == 1)) return;
    _debounce?.cancel();
    _job?.stop();
    _cloudJob?.stop();
    _cloudJob = null;
    setState(() => _fullText = tab == 1);
    if (!_fullText) {
      ref.read(searchQueryProvider.notifier).state = _controller.text;
    }
  }

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _focusNode = FocusNode();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(searchQueryProvider.notifier).state = '';
      FocusScope.of(context).requestFocus(_focusNode);
    });
  }

  @override
  void dispose() {
    _cancelSearch();
    _tabs?.dispose();
    _canSubmit.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    _canSubmit.value = value.trim().isNotEmpty;
    final hadResults = _job != null || _cloudJob != null;
    _cancelSearch();
    if (hadResults) setState(() {});
    if (_fullText) return;
    _debounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(searchQueryProvider.notifier).state = value;
    });
  }

  void _clearQuery() {
    _controller.clear();
    _canSubmit.value = false;
    setState(_cancelSearch);
    ref.read(searchQueryProvider.notifier).state = '';
  }

  @override
  Widget build(BuildContext context) {
    final scope = ref.watch(librarySearchScopeProvider);
    final query = ref.watch(searchQueryProvider);
    final asyncResult = widget.comics
        ? ref.watch(bookListProvider).whenData((_) {
            final needle = query.trim().toLowerCase();
            if (needle.isEmpty) return SearchResultData.empty;
            final books = ref.read(bookListProvider.notifier).library;
            return SearchResultData(
                books: books
                    .where((book) =>
                        book.isComic &&
                        ((scope != LibrarySearchScope.author &&
                                book.title.toLowerCase().contains(needle)) ||
                            (scope != LibrarySearchScope.title &&
                                book.author.toLowerCase().contains(needle))))
                    .toList(),
                noteGroups: const []);
          })
        : ref.watch(searchResultProvider);

    final l = L10n.of(context);
    final appBar = AppBar(
      bottom: widget.comics
          ? null
          : TabBar(
              tabs: [Tab(text: l.libraryMetadata), Tab(text: l.libraryText)],
              controller: _tabs,
            ),
      forceMaterialTransparency: true,
      titleSpacing: 0,
      title: Padding(
        padding: const EdgeInsets.only(right: 8.0),
        child: ValueListenableBuilder(
            valueListenable: _controller,
            builder: (context, value, _) => TextField(
                  controller: _controller,
                  focusNode: _focusNode,
                  decoration: InputDecoration(
                    hintText: widget.comics
                        ? l.shelfComicSearch
                        : _fullText
                            ? l.libraryQuery
                            : l.searchBooksOrNotes,
                    hintMaxLines: 1,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: value.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: _clearQuery,
                          ),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(32)),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  textInputAction: TextInputAction.search,
                  onChanged: _onQueryChanged,
                  onSubmitted: (_) => _submit(),
                )),
      ),
    );

    if (asyncResult.asData != null && !asyncResult.isLoading) {
      _displayScope = scope;
      _displayQuery = query.trim();
    }
    final metadata = Column(children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Wrap(spacing: 6, children: [
          for (final option in LibrarySearchScope.values)
            if (!widget.comics || option != LibrarySearchScope.notes)
              ChoiceChip(
                label: Text(switch (option) {
                  LibrarySearchScope.all => l.bookshelfAll,
                  LibrarySearchScope.title => l.bookshelfTitle,
                  LibrarySearchScope.author => l.bookshelfAuthor,
                  LibrarySearchScope.notes => l.navBarNotes,
                }),
                showCheckmark: false,
                selected: scope == option,
                onSelected: (_) => ref
                    .read(librarySearchScopeProvider.notifier)
                    .state = option,
              ),
        ]),
      ),
      Expanded(
        child: ValueListenableBuilder(
          valueListenable: _controller,
          builder: (context, input, child) {
            // Keep the result subtree intact, including while debouncing.
            final loading = asyncResult.isLoading ||
                (!_fullText && input.text.trim() != query.trim());
            return RefreshOverlay(
              loading: loading,
              onRetry: asyncResult.hasError && !loading
                  ? () {
                      if (widget.comics) {
                        ref.invalidate(bookListProvider);
                      } else {
                        ref.invalidate(searchResultProvider);
                      }
                    }
                  : null,
              child: child!,
            );
          },
          child: asyncResult.when(
            skipLoadingOnReload: true,
            skipError: true,
            data: (result) {
              if (_displayQuery.isEmpty || query.trim().isEmpty) {
                return Center(
                  child: Text(
                    L10n.of(context).startTypingToSearch,
                  ),
                );
              }
              return SingleChildScrollView(
                key: const PageStorageKey('metadata'),
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    spacing: 24,
                    children: [
                      if (_displayScope != LibrarySearchScope.notes)
                        _SearchResult(
                            title: widget.comics ? l.shelfComics : l.books,
                            empty: result.books.isEmpty,
                            child: _SearchBookResult(books: result.books)),
                      if (!widget.comics &&
                          (_displayScope == LibrarySearchScope.notes ||
                              _displayScope == LibrarySearchScope.all))
                        _SearchResult(
                            title: L10n.of(context).notes,
                            empty: result.noteGroups.isEmpty,
                            child: _SearchNoteResult(group: result.noteGroups)),
                    ],
                  ),
                ),
              );
            },
            loading: () => const SizedBox.expand(),
            error: (_, __) => const SizedBox.expand(),
          ),
        ),
      ),
    ]);

    return Scaffold(
      appBar: appBar,
      body: widget.comics
          ? metadata
          : TabBarView(
              controller: _tabs,
              children: [
                metadata,
                ValueListenableBuilder(
                  valueListenable: _canSubmit,
                  builder: (context, enabled, _) => Column(children: [
                    if (LibraryWorkspace.cloud)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                        child: Wrap(spacing: 8, children: [
                          for (final cloud in [true, false])
                            ChoiceChip(
                                label: Text(cloud
                                    ? l.libraryCloudScope
                                    : l.libraryDeviceScope),
                                selected: _cloud == cloud,
                                onSelected: (_) {
                                  if (cloud == _cloud) return;
                                  setState(() {
                                    _cancelSearch();
                                    _cloud = cloud;
                                  });
                                }),
                        ]),
                      ),
                    Expanded(
                        child: _cloud
                            ? CloudLibraryResults(
                                job: _cloudJob,
                                semantic: _cloudSemantic,
                                onSemantic: (value) => setState(() {
                                  _cancelSearch();
                                  _cloudSemantic = value;
                                }),
                                onSubmit: enabled ? _submit : null,
                                onStop: () => setState(_cancelSearch),
                              )
                            : LibraryResults(
                                job: _job,
                                semantic: _semantic,
                                onSemantic: (value) => setState(() {
                                  _cancelSearch();
                                  _semantic = value;
                                }),
                                onSubmit: enabled ? _submit : null,
                                onStop: () => setState(() => _job?.stop()),
                              )),
                  ]),
                ),
              ],
            ),
    );
  }
}

class _SearchResult extends ConsumerWidget {
  const _SearchResult({
    required this.title,
    required this.child,
    required this.empty,
  });

  final String title;
  final Widget child;
  final bool empty;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(context)
              .textTheme
              .titleLarge!
              .copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        FilledContainer(
          width: double.infinity,
          padding: const EdgeInsets.all(12.0),
          child: empty
              ? Center(
                  child: Text(
                    L10n.of(context).nothingHere,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                )
              : child,
        ),
      ],
    );
  }
}

class _SearchBookResult extends ConsumerWidget {
  const _SearchBookResult({required this.books});

  final List<Book> books;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isMany = books.length > 6;
    final manyFactor = isMany ? 2 : 1;

    final coverWidth = Prefs().bookCoverWidth / 1.5;
    final tileHeight = coverWidth * 2.1 + 55;
    final booksSectionHeight = tileHeight * manyFactor + 32;

    return SizedBox(
      height: booksSectionHeight,
      child: GridView.builder(
        scrollDirection: Axis.horizontal,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: manyFactor,
          mainAxisSpacing: 16,
          crossAxisSpacing: 16,
          childAspectRatio: 2.1 / 1,
        ),
        itemBuilder: (context, index) {
          final book = books[index];
          return BookItem(book: book);
        },
        itemCount: books.length,
        padding: const EdgeInsets.only(bottom: 8),
      ),
    );
  }
}

class _SearchNoteResult extends ConsumerWidget {
  const _SearchNoteResult({required this.group});

  final List<SearchNoteGroup> group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(spacing: 18, children: [
      ...group.map((item) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.book.title,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              SizedBox(height: 4),
              FilledContainer(
                  radius: 16,
                  color: Theme.of(context).scaffoldBackgroundColor,
                  child: Column(
                    children: [
                      ...item.notes.map(
                        (note) => Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: BookNoteTile(
                            backgroundColor:
                                Theme.of(context).scaffoldBackgroundColor,
                            note: note,
                            margin: EdgeInsets.zero,
                            onTap: () {
                              openNoteSource(ref, context, item.book, note);
                            },
                          ),
                        ),
                      ),
                    ],
                  )),
            ],
          ))
    ]);
  }
}
