part of 'online_shelf.dart';

typedef _Book = CloudBookListEntry;

extension on _Book {
  String get format => (blob.format ?? '').toLowerCase();
  String get shelf => FolderOrder.shelfOf(format);
  String get id => record.bookKey;
  bool get readable =>
      blob.hasFile &&
      const {'epub', 'pdf', 'cbz', 'mobi', 'azw3', 'fb2'}.contains(format);
  DateTime? get lastRead {
    final stamp = record.lastReadAtIso;
    if (stamp != null && stamp.isNotEmpty) return DateTime.tryParse(stamp);
    if (record.lastReadPosition.isEmpty && record.readingPercentage <= 0) {
      return null;
    }
    return DateTime.tryParse(record.progressUpdateTimeIso);
  }

  ComicProgress get comic => ComicProgress.parse(record.lastReadPosition);
  bool get finished => format == 'cbz'
      ? comic.total > 0 &&
          comic.page == comic.total &&
          record.readingPercentage >= 1
      : record.readingPercentage >= .98;
  int get percent => (record.readingPercentage.clamp(0, 1) * 100).round().clamp(
      0,
      finished
          ? 100
          : format == 'cbz'
              ? 99
              : 97);
}

class _Cell {
  _Cell.book(_Book item)
      : group = null,
        books = [item];
  _Cell.folder(this.group) : books = [];

  final SyncGroupRecord? group;
  final List<_Book> books;
  String get title => group?.name ?? books.first.record.title;

  void orderFolder(String view) {
    final keys = FolderOrder.keys(
        group!.shelfOrders, group!.manualOrder, view, books.map((b) => b.id));
    if (keys.isEmpty) return;
    final rank = {for (final (i, key) in keys.indexed) key: i};
    books.sort((a, b) {
      final order =
          (rank[a.id] ?? rank.length).compareTo(rank[b.id] ?? rank.length);
      return order != 0 ? order : _byImport(a, b);
    });
  }
}

int _byImport(_Book a, _Book b) {
  final date = _compareDate(DateTime.tryParse(a.record.createTimeIso),
      DateTime.tryParse(b.record.createTimeIso));
  return date == 0 ? a.id.compareTo(b.id) : date;
}

int _compareDate(DateTime? a, DateTime? b) => a == null
    ? (b == null ? 0 : -1)
    : b == null
        ? 1
        : a.compareTo(b);

/// Build both shelves once per server snapshot, never on a search keystroke.
/// A folder occupies the first matching book's slot. Its internal order must
/// not affect either that slot or the choice of book to resume.
class _ShelfData {
  _ShelfData(List<_Book> books, List<SyncGroupRecord> groups, this.prefs) {
    final names = <String, String>{};
    String textKey(String text) => names.putIfAbsent(text, () {
          try {
            return PinyinHelper.getPinyin(text, separator: '').toLowerCase();
          } catch (_) {
            return text.toLowerCase();
          }
        });
    final field = prefs['sortField'] ?? 'lastReadTime';
    final ascending = prefs['sortOrder'] == 'ascending';
    final sorted = books.where((b) => !b.record.isDeleted).toList();
    final dates = <_Book, DateTime?>{};
    DateTime? stamp(_Book book) => dates.putIfAbsent(
        book,
        () => field == 'importTime'
            ? DateTime.tryParse(book.record.createTimeIso)
            : book.lastRead);
    sorted.sort((a, b) {
      final diff = switch (field) {
        'title' =>
          compareNatural(textKey(a.record.title), textKey(b.record.title)),
        'author' =>
          compareNatural(textKey(a.record.author), textKey(b.record.author)),
        'progress' =>
          a.record.readingPercentage.compareTo(b.record.readingPercentage),
        _ => _compareDate(stamp(a), stamp(b)),
      };
      if (diff == 0) return a.id.compareTo(b.id);
      return ascending ? diff : -diff;
    });
    final folders = {
      for (final g in groups)
        if (!g.isDeleted && g.groupKey != 'group:root') g.groupKey: g,
    };
    for (final book in sorted) {
      final shelf = shelves[book.shelf]!;
      shelf.books.add(book);
      if (!list &&
          field == 'lastReadTime' &&
          !ascending &&
          shelf.recent == null &&
          book.readable &&
          book.lastRead != null &&
          !book.finished) {
        shelf.recent = book;
      }
      final group = folders[book.record.groupKey];
      if (group == null ||
          group.shelf != null &&
              !FolderOrder.accepts(group.shelf, book.shelf)) {
        shelf.cells.add(_Cell.book(book));
      } else {
        final cell = shelf.folders.putIfAbsent(group.groupKey, () {
          final folder = _Cell.folder(group);
          shelf.cells.add(folder);
          return folder;
        });
        cell.books.add(book);
      }
    }
    for (final entry in shelves.entries) {
      for (final cell in entry.value.folders.values) {
        cell.orderFolder(entry.key);
      }
    }
  }

  final Map<String, dynamic> prefs;
  final shelves = {'book': _Shelf(), 'comic': _Shelf()};
  bool get list => prefs['bookshelfListView'] == true;
  String get home => prefs['webShelfHome'] == 'comic' ? 'comic' : 'book';
  double get width {
    final value = prefs['bookCoverWidth'];
    return value is num && value >= 80 && value <= 260 && value % 10 == 0
        ? value.toDouble()
        : 120;
  }
}

class _Shelf {
  final books = <_Book>[];
  final cells = <_Cell>[];
  final folders = <String, _Cell>{};
  _Book? recent;

  List<_Cell> results(String query, _Cell? folder) {
    if (query.isEmpty && folder == null) return cells;
    return [
      for (final b in folder?.books ?? books)
        if ('${b.record.title} ${b.record.author}'
            .toLowerCase()
            .contains(query))
          _Cell.book(b),
    ];
  }
}
