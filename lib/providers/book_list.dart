import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/enums/sort_field.dart';
import 'package:anx_reader/enums/sort_order.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/tags.dart'
    show kNoTagFilterId, tagSelectionProvider;
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:collection/collection.dart' show compareNatural;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lpinyin/lpinyin.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'book_list.g.dart';

// A null preference selects comics in a comics-only library on first launch.
final comicsShelfProvider = StateProvider<bool?>((ref) => null);

const _finishedPercent = 98;

DateTime? shelfLastRead(Book book) =>
    book.lastReadAt ??
    (book.lastReadPosition.isNotEmpty || book.readingPercentage > 0
        ? book.updateTime
        : null);

/// A rounded percentage must not move an unfinished book over its finish line.
int shelfPercent(Book book) {
  final rounded = (book.readingPercentage.clamp(0, 1) * 100).round();
  if (shelfStatus(book) == ReadingStatusFilter.finished) return rounded;
  return rounded.clamp(0, book.isComic ? 99 : _finishedPercent - 1);
}

ReadingStatusFilter shelfStatus(Book book) {
  if (book.isComic) {
    final progress = ComicProgress.parse(book.lastReadPosition);
    if (progress.total == 0) return ReadingStatusFilter.notStarted;
    return progress.page == progress.total
        ? ReadingStatusFilter.finished
        : ReadingStatusFilter.reading;
  }
  if (book.readingPercentage >= _finishedPercent / 100) {
    return ReadingStatusFilter.finished;
  }
  if (book.readingPercentage <= .02) return ReadingStatusFilter.notStarted;
  return ReadingStatusFilter.reading;
}

@riverpod
class BookList extends _$BookList {
  // Keep the unfiltered counts available when a tag or status has no matches.
  List<Book>? _library;
  bool hasRecentlyDeleted = false;
  Iterable<Book> get library =>
      _library ?? state.valueOrNull?.expand((group) => group) ?? const <Book>[];

  void showComics() => selectShelf(true);

  void selectShelf(bool comics) {
    final selection = ref.read(comicsShelfProvider.notifier);
    final status = ref.read(readingStatusFilterNotifierProvider.notifier);
    final tags = ref.read(tagSelectionProvider.notifier);
    selection.state = comics;
    status.clear();
    tags.clear();
  }

  List<List<Book>> groupBooks(List<Book> books) {
    final groupedBooks = <List<Book>>[];
    final folders = <(int, bool), List<Book>>{};
    for (final book in books) {
      if (book.groupId == 0) {
        groupedBooks.add([book]);
      } else {
        final members = folders.putIfAbsent((book.groupId, book.isComic), () {
          final group = <Book>[];
          groupedBooks.add(group);
          return group;
        });
        members.add(book);
      }
    }
    return groupedBooks;
  }

  List<Book> sortBooks(List<Book> books) {
    final field = Prefs().sortField;
    final ascending = Prefs().sortOrder == SortOrderEnum.ascending;
    final pinyin = <String, String>{};
    String textKey(String text) => pinyin.putIfAbsent(text, () {
          try {
            // The default separator also splits each digit of a volume number.
            return PinyinHelper.getPinyin(text, separator: '').toLowerCase();
          } catch (_) {
            return text.toLowerCase();
          }
        });
    books.sort((a, b) {
      int compareResult;
      switch (field) {
        case SortFieldEnum.title:
          compareResult = compareNatural(textKey(a.title), textKey(b.title));
          break;
        case SortFieldEnum.author:
          compareResult = compareNatural(textKey(a.author), textKey(b.author));
          break;
        case SortFieldEnum.lastReadTime:
          final left = shelfLastRead(a), right = shelfLastRead(b);
          compareResult = left == null
              ? (right == null ? 0 : -1)
              : (right == null ? 1 : left.compareTo(right));
          break;
        case SortFieldEnum.progress:
          compareResult = a.readingPercentage.compareTo(b.readingPercentage);
          break;
        case SortFieldEnum.importTime:
          compareResult = a.createTime.compareTo(b.createTime);
          break;
      }
      if (compareResult == 0) return _key(a).compareTo(_key(b));
      return ascending ? compareResult : -compareResult;
    });
    return books;
  }

  final _manual = <(int, bool), Map<String, int>>{};
  final _owners = <int, String?>{};
  String? folderShelf(int id) {
    final owner = _owners[id];
    if (_owners.containsKey(id)) return owner;
    final shelves = library
        .where((b) => b.groupId == id && !b.isDeleted)
        .map(FolderScope.of)
        .toSet();
    return shelves.length > 1 ? 'mixed' : shelves.firstOrNull;
  }

  String _key(Book book) => SyncKeyBuilder.bookKey(
      fileMd5: book.md5, filePath: book.filePath, title: book.title);

  List<Book> orderedFolder(List<Book> books) {
    final group = [...books];
    if (group.isEmpty) return group;
    final order = _manual[(group.first.groupId, group.first.isComic)];
    if (order == null) return group;
    group.sort((a, b) {
      final i = order[_key(a)] ?? order.length;
      final j = order[_key(b)] ?? order.length;
      if (i != j) return i.compareTo(j);
      final created = a.createTime.compareTo(b.createTime);
      return created != 0 ? created : _key(a).compareTo(_key(b));
    });
    return group;
  }

  bool isManual(int id, {bool? comic}) => comic == null
      ? _manual.containsKey((id, true)) || _manual.containsKey((id, false))
      : _manual.containsKey((id, comic));

  Future<void> saveFolderOrder(List<Book> books, {bool reset = false}) async {
    final id = books.first.groupId, shelf = FolderScope.of(books.first);
    if (id <= 0 ||
        books.any((b) => b.groupId != id || FolderScope.of(b) != shelf)) {
      throw StateError('Invalid folder');
    }
    final db = await bookDao.database;
    await db.transaction((txn) async {
      await FolderScope.checkMove(txn, id, shelf);
      final group =
          (await txn.query('tb_groups', where: 'id=?', whereArgs: [id])).single;
      final rows = await txn.query('tb_books',
          where: 'group_id=? AND is_deleted=0', whereArgs: [id]);
      final members = rows
          .map(Book.fromDb)
          .where((b) => FolderScope.of(b) == shelf)
          .map(_key)
          .toSet();
      final keys = books.map(_key).toList();
      if (keys.length != members.length || !keys.toSet().containsAll(members)) {
        throw StateError('Folder contents changed');
      }
      final order = reset ? <String>[] : keys;
      await txn.update(
          'tb_groups',
          {
            'manual_order': FolderOrder.project(
                group['manual_order'] as String?, members, order),
            'shelf_orders': FolderOrder.edit(
                group['shelf_orders'] as String?, shelf, order),
            'update_time': DateTime.now().toIso8601String(),
          },
          where: 'id=?',
          whereArgs: [id]);
    });
    SyncDirtyTracker.instance.markCoreDirty(bookIds: books.map((b) => b.id));
    await refresh();
  }

  Future<List<List<Book>>> _buildWithFilters({String? query}) async {
    final status = ref.watch(readingStatusFilterNotifierProvider);
    final selectedTags = ref.watch(tagSelectionProvider);

    final bin = RecentlyDeleted(await bookDao.database);
    if (query == null) {
      try {
        await bin.reconcile();
      } on FileSystemException catch (e) {
        AnxLog.warning(
            'Cannot refresh recoverable book files (${e.osError?.errorCode})');
      }
      hasRecentlyDeleted = await bin.hasEntries();
    }
    final books = await bookDao.selectNotDeleteBooks();
    final filteredByQuery = query == null || query.isEmpty
        ? books
        : books
            .where(
              (book) =>
                  book.title.contains(query) || book.author.contains(query),
            )
            .toList();

    final filteredByStatus = status == ReadingStatusFilter.none
        ? filteredByQuery
        : filteredByQuery.where((book) => shelfStatus(book) == status).toList();

    List<Book> filteredByTags = filteredByStatus;
    if (selectedTags.isNotEmpty) {
      final tagMap = await bookTagDao.bookIdToTagIds(
          bookIds: filteredByStatus.map((b) => b.id).toList());
      if (selectedTags.contains(kNoTagFilterId)) {
        // Filter books without any tags
        filteredByTags = filteredByStatus.where((book) {
          final tags = tagMap[book.id];
          return tags == null || tags.isEmpty;
        }).toList();
      } else {
        // Filter books that contain all selected tags
        filteredByTags = filteredByStatus.where((book) {
          final tags = tagMap[book.id];
          if (tags == null || tags.isEmpty) return false;
          return selectedTags.every((id) => tags.contains(id));
        }).toList();
      }
    }

    _library = books;
    final sortedBooks = sortBooks(filteredByTags);
    final groups = groupBooks(sortedBooks);
    final db = await bookDao.database;
    final records = await db.query('tb_groups',
        columns: ['id', 'manual_order', 'shelf', 'shelf_orders'],
        where: 'id!=0 AND is_deleted=0');
    _manual.clear();
    _owners.clear();
    final members = <(int, bool), List<String>>{};
    for (final book in books) {
      if (book.groupId > 0) {
        (members[(book.groupId, book.isComic)] ??= []).add(_key(book));
      }
    }
    for (final record in records) {
      final id = record['id'] as int;
      final hasBooks = members.containsKey((id, false));
      final hasComics = members.containsKey((id, true));
      _owners[id] = record['shelf'] as String? ??
          (hasBooks
              ? (hasComics ? 'mixed' : 'book')
              : (hasComics ? 'comic' : null));

      for (final comic in [false, true]) {
        final matching = members[(id, comic)];
        if (matching == null) continue;
        final keys = FolderOrder.keys(
            record['shelf_orders'] as String?,
            record['manual_order'] as String?,
            comic ? 'comic' : 'book',
            matching);
        if (keys.isNotEmpty) {
          _manual[(id, comic)] = {for (final (i, k) in keys.indexed) k: i};
        }
      }
    }
    return groups.map(orderedFolder).toList();
  }

  Timer? _progressRefresh;

  // Persist positions immediately, but coalesce shelf queries during a flick.
  void scheduleProgressRefresh() {
    _progressRefresh?.cancel();
    _progressRefresh =
        Timer(const Duration(milliseconds: 350), ref.invalidateSelf);
  }

  @override
  Future<List<List<Book>>> build() async {
    ref.onDispose(() => _progressRefresh?.cancel());
    return _buildWithFilters();
  }

  Future<void> refresh() async {
    state = AsyncData(await _buildWithFilters());
  }

  /// Use the same group table as books, without rewriting the last-read
  /// date, page or any metadata held by an older, still-open folder.
  Future<void> groupComics(List<Book> books,
      {int? target, String? name}) async {
    if (books.isEmpty || books.any((book) => !book.isComic)) {
      throw ArgumentError('Expected comic volumes');
    }
    return _assignGroup(books, target: target, name: name);
  }

  Future<void> createBookGroup(List<Book> books, {int? target}) {
    if (books.isEmpty ||
        books.any((b) => b.isComic) ||
        (target == null && books.length < 2)) {
      throw ArgumentError('Expected ordinary books');
    }
    return _assignGroup(books, target: target);
  }

  Future<void> _assignGroup(List<Book> books,
      {int? target, String? name}) async {
    final db = await bookDao.database;
    await db.transaction((txn) async {
      var id = target;
      if (id == null) {
        id = await FolderScope.create(
            txn,
            name?.trim().isNotEmpty == true ? name!.trim() : books.first.title,
            FolderScope.of(books.first));
      } else {
        await FolderScope.checkMove(txn, id, FolderScope.of(books.first));
      }
      for (final old in books.map((b) => b.groupId).toSet()) {
        if (old != id) await FolderScope.remember(txn, old);
      }
      for (final book in books) {
        final count = await txn.update('tb_books', {'group_id': id},
            where:
                'id = ? AND is_deleted = 0 AND file_path = ? AND group_id = ?',
            whereArgs: [book.id, book.filePath, book.groupId]);
        if (count != 1) throw StateError('Book changed');
      }
    });
    SyncDirtyTracker.instance.markCoreDirty(bookIds: books.map((b) => b.id));
    ref.invalidate(groupDaoProvider);
    await refresh();
  }

  Future<void> createNamedFolder(Book book, String name) =>
      _assignGroup([book], name: name);

  void reorder(List<List<Book>> books) {
    state = AsyncData(books);
  }

  void moveBookToTop(int bookId) {
    var groups = state.value!.map((group) {
      if (!isManual(group.first.groupId, comic: group.first.isComic) &&
          group.any((book) => book.id == bookId)) {
        return [
          group.firstWhere((book) => book.id == bookId),
          ...group.where((b) => b.id != bookId)
        ];
      }
      return group;
    }).toList();

    state = AsyncData([
      groups.firstWhere((group) => group.any((book) => book.id == bookId)),
      ...groups.where((group) => group.every((book) => book.id != bookId))
    ]);
  }

  Future<void> search(String? value) async {
    state = AsyncData(await _buildWithFilters(query: value));
  }
}
