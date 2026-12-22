import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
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
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lpinyin/lpinyin.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'book_list.g.dart';

// A null preference selects comics in a comics-only library on first launch.
final comicsShelfProvider = StateProvider<bool?>((ref) => null);

const _finishedPercent = 98;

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
    var groupedBooks = <List<Book>>[];
    for (var book in books) {
      if (book.groupId == 0) {
        groupedBooks.add([book]);
      } else {
        var existingGroup = groupedBooks.firstWhere(
          (group) =>
              group.first.groupId == book.groupId &&
              group.first.isComic == book.isComic,
          orElse: () => [],
        );
        if (existingGroup.isEmpty) {
          groupedBooks.add([book]);
        } else {
          existingGroup.add(book);
        }
      }
    }
    return groupedBooks;
  }

  int getChineseCompareResult(String a, String b) {
    String pinyina = '';
    String pinyinb = '';
    try {
      pinyina = PinyinHelper.getPinyin(a, format: PinyinFormat.WITHOUT_TONE);
    } catch (e) {
      pinyina = a;
    }
    try {
      pinyinb = PinyinHelper.getPinyin(b, format: PinyinFormat.WITHOUT_TONE);
    } catch (e) {
      pinyinb = b;
    }

    return pinyina.compareTo(pinyinb);
  }

  List<Book> sortBooks(List<Book> books) {
    books.sort((a, b) {
      int compareResult;
      switch (Prefs().sortField) {
        case SortFieldEnum.title:
          compareResult = getChineseCompareResult(a.title, b.title);
          break;
        case SortFieldEnum.author:
          compareResult = getChineseCompareResult(a.author, b.author);
          break;
        case SortFieldEnum.lastReadTime:
          compareResult = a.updateTime.compareTo(b.updateTime);
          break;
        case SortFieldEnum.progress:
          compareResult = a.readingPercentage.compareTo(b.readingPercentage);
          break;
        case SortFieldEnum.importTime:
          compareResult = a.createTime.compareTo(b.createTime);
          break;
      }
      return Prefs().sortOrder == SortOrderEnum.ascending
          ? compareResult
          : -compareResult;
    });
    return books;
  }

  final _manual = <int, Map<String, int>>{};

  String _key(Book book) => SyncKeyBuilder.bookKey(
      fileMd5: book.md5, filePath: book.filePath, title: book.title);

  List<Book> orderedFolder(List<Book> books) {
    final group = [...books];
    if (group.isEmpty) return group;
    final order = _manual[group.first.groupId];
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

  bool isManual(int id) => _manual.containsKey(id);

  Future<void> saveFolderOrder(List<Book> books, {bool reset = false}) async {
    final id = books.first.groupId;
    if (id <= 0 || books.any((b) => b.groupId != id)) {
      throw StateError('Invalid folder');
    }
    final db = await bookDao.database;
    final keys = reset ? <String>[] : books.map(_key).toSet().toList();
    final count = await db.update(
        'tb_groups',
        {
          'manual_order': jsonEncode(keys),
          'update_time': DateTime.now().toIso8601String(),
        },
        where: 'id = ? AND is_deleted = 0',
        whereArgs: [id]);
    if (count != 1) throw StateError('Folder unavailable');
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
    if (groups.any((g) => g.first.groupId > 0)) {
      final db = await bookDao.database;
      final records = await db.query('tb_groups',
          columns: ['id', 'manual_order'],
          where: 'manual_order IS NOT NULL AND is_deleted = 0');
      _manual.clear();
      for (final record in records) {
        try {
          final keys = jsonDecode(record['manual_order'] as String);
          if (keys is List &&
              keys.isNotEmpty &&
              keys.every((k) => k is String)) {
            _manual[record['id'] as int] = {
              for (final (i, k) in keys.indexed) k as String: i
            };
          }
        } on FormatException {
          // Keep the shelf usable if a remote order is malformed.
        }
      }
      return groups.map(orderedFolder).toList();
    }
    return groups;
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
        final now = DateTime.now();
        final rows = await txn
            .rawQuery('SELECT COALESCE(MAX(id), 0) + 1 AS id FROM tb_groups');
        id = (rows.single['id'] as num).toInt();
        await txn.insert('tb_groups', {
          'id': id,
          'name': name?.trim().isNotEmpty == true
              ? name!.trim()
              : books.first.title,
          'parent_id': 0,
          'is_deleted': 0,
          'create_time': now.toIso8601String(),
          'update_time': now.toIso8601String(),
        });
      } else if (id != 0) {
        final members = await txn.rawQuery(
            'SELECT b.file_path FROM tb_books b JOIN tb_groups g ON g.id = b.group_id '
            'WHERE b.group_id = ? AND b.is_deleted = 0 AND g.is_deleted = 0',
            [id]);
        if (members.isEmpty ||
            members.any((row) =>
                (row['file_path'] as String).toLowerCase().endsWith('.cbz') !=
                books.first.isComic)) {
          throw StateError('Group no longer available');
        }
      }
      for (final book in books) {
        final count = await txn.update('tb_books', {'group_id': id},
            where:
                'id = ? AND is_deleted = 0 AND file_path = ? AND group_id = ?',
            whereArgs: [book.id, book.filePath, book.groupId]);
        if (count != 1) throw StateError('Book changed');
      }
      for (final old in books.map((b) => b.groupId).toSet()) {
        if (old == 0 || old == id) continue;
        await txn.delete('tb_groups',
            where:
                'id = ? AND NOT EXISTS (SELECT 1 FROM tb_books WHERE group_id = ? AND is_deleted = 0) '
                'AND NOT EXISTS (SELECT 1 FROM tb_groups WHERE parent_id = ?)',
            whereArgs: [old, old, old]);
      }
    });
    SyncDirtyTracker.instance.markCoreDirty(bookIds: books.map((b) => b.id));
    ref.invalidate(groupDaoProvider);
    await refresh();
  }

  void reorder(List<List<Book>> books) {
    state = AsyncData(books);
  }

  void moveBookToTop(int bookId) {
    var groups = state.value!.map((group) {
      if (!isManual(group.first.groupId) &&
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
