import 'package:anx_reader/dao/search_repository.dart';
import 'package:anx_reader/models/search_note_group.dart';
import 'package:anx_reader/models/search_result_data.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final searchRepositoryProvider = Provider<SearchRepository>((ref) {
  return const SearchRepository();
});

final searchQueryProvider = StateProvider.autoDispose<String>((ref) => '');

final librarySearchScopeProvider =
    StateProvider.autoDispose<LibrarySearchScope>(
        (ref) => LibrarySearchScope.all);

final searchResultProvider =
    FutureProvider.autoDispose<SearchResultData>((ref) async {
  final query = ref.watch(searchQueryProvider);
  final scope = ref.watch(librarySearchScopeProvider);
  final repository = ref.watch(searchRepositoryProvider);
  final trimmed = query.trim();

  if (trimmed.isEmpty) {
    return SearchResultData.empty;
  }

  final result = await repository.search(trimmed, scope: scope);
  final noteGroups = result.noteGroups
      .where((entry) => !entry.book.isComic)
      .map(
        (entry) => SearchNoteGroup(
          book: entry.book,
          notes: entry.notes,
        ),
      )
      .toList(growable: false);

  return SearchResultData(
    books: result.books.where((book) => !book.isComic).toList(growable: false),
    noteGroups: noteGroups,
  );
});
