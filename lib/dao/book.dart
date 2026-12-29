import 'package:anx_reader/dao/base_dao.dart';
import 'package:anx_reader/models/book.dart';

enum BookSearchField { title, author }

class BookDao extends BaseDao {
  BookDao();

  static const String table = 'tb_books';

  Future<int> save(Book book) async {
    if (book.id != -1) {
      // An explicit re-import may revive the same edition. A late save
      // from an open metadata form must not undo a subsequent deletion.
      await _writeBook(book, reimport: true);
      return book.id;
    }
    return insert(table, book.toMap());
  }

  Future<int> insertBook(Book book) => save(book);

  Future<void> updateBook(Book book) => _writeBook(book, reimport: false);

  Future<void> _writeBook(Book book, {required bool reimport}) async {
    final values = book.toMap();
    // Metadata edits and cover repair must not change the last-read sort key.
    // Reader progress writes update_time through updateReadingProgress.
    values.remove('update_time');
    values.remove('last_read_at');
    if (reimport && !book.isDeleted) values['deleted_at_ms'] = null;
    final count = await update(
      table,
      values,
      changedBookId: book.id,
      where: reimport
          ? "id = ? AND (deleted_at_ms IS NULL OR file_md5 = ?)"
          : "id = ? AND deleted_at_ms IS NULL",
      whereArgs: [book.id, if (reimport) book.md5],
    );
    if (count != 1) throw StateError('Book changed or no longer available');
  }

  /// Opening a readable edition changes only its activity time. Preserve a
  /// different device's position even if it arrived during viewer startup.
  Future<bool> recordReadingOpen(Book book, DateTime now) async {
    final stamp = now.toUtc().toIso8601String();
    final count = await update(table, {'last_read_at': stamp},
        changedBookId: book.id,
        where:
            "id=? AND is_deleted=0 AND file_path=? AND COALESCE(file_md5,'')=? "
            'AND last_read_position=? AND reading_percentage=? '
            'AND (last_read_at IS NULL OR julianday(last_read_at)<julianday(?))',
        whereArgs: [book.id, book.filePath, book.md5 ?? '',
          book.lastReadPosition, book.readingPercentage, stamp]);
    if (count == 1) book.lastReadAt = now;
    return count == 1;
  }

  /// Updates ONLY reading-progress columns (`last_read_position`,
  /// `reading_percentage`, `update_time`) for [bookId], preserving all other
  /// metadata (`title`, `cover_path`, `group_id`, `rating`, `description`, etc.)
  /// and verifying that the row still matches the expected non-deleted book.
  ///
  /// Returns `true` when the matching row was updated, or `false` if the book
  /// was deleted or replaced in the database.
  Future<bool> updateReadingProgress({
    required int bookId,
    required String lastReadPosition,
    required double readingPercentage,
    required DateTime updateTime,
    required String expectedFilePath,
    String? expectedMd5,
    bool onlyIfUnread = false,
  }) async {
    final whereParts = <String>['id = ?', 'is_deleted = 0', 'file_path = ?'];
    final whereArgs = <Object?>[bookId, expectedFilePath];
    if (onlyIfUnread) {
      // The first location can arrive after a sync has already opened the book.
      whereParts.add("COALESCE(last_read_position, '') = ''");
    }
    if (expectedMd5 != null && expectedMd5.isNotEmpty) {
      // The Windows SQLite build treats double quotes as identifiers.
      whereParts.add("(file_md5 = ? OR file_md5 IS NULL OR file_md5 = '')");
      whereArgs.add(expectedMd5);
    }

    final updatedRows = await update(
      table,
      {
        'last_read_position': lastReadPosition,
        'reading_percentage': readingPercentage,
        'update_time': updateTime.toUtc().toIso8601String(),
        'last_read_at': updateTime.toUtc().toIso8601String(),
      },
      changedBookId: bookId,
      where: whereParts.join(' AND '),
      whereArgs: whereArgs,
    );
    return updatedRows > 0;
  }

  Future<List<Book>> selectBooks({bool includeDeleted = true}) {
    return queryList(
      table,
      mapper: Book.fromDb,
      where: includeDeleted ? null : 'is_deleted = 0',
      orderBy: """julianday(COALESCE(last_read_at,
          CASE WHEN last_read_position <> '' OR reading_percentage > 0
            THEN update_time END)) DESC, create_time DESC""",
    );
  }

  Future<List<Book>> selectNotDeleteBooks() {
    return selectBooks(includeDeleted: false);
  }

  Future<Book> selectBookById(int id) async {
    final book = await querySingle(
      table,
      mapper: Book.fromDb,
      where: 'id = ?',
      whereArgs: [id],
    );

    if (book == null) {
      throw StateError('Book with id $id not found');
    }
    return book;
  }

  Future<List<String>> getCurrentBooks() async {
    final books = await selectNotDeleteBooks();
    return books.map((book) => book.filePath).toList(growable: false);
  }

  Future<List<String>> getCurrentCover() async {
    final books = await selectNotDeleteBooks();
    return books.map((book) => book.coverPath).toList(growable: false);
  }

  Future<List<Book>> selectAllBooks() {
    return selectBooks();
  }

  Future<Book?> getBookByMd5(String md5) {
    return querySingle(
      table,
      mapper: Book.fromDb,
      where: 'file_md5 = ?',
      whereArgs: [md5],
    );
  }

  /// A cloud result identifies the file, but cannot distinguish two local
  /// records for the same file. Leave an ambiguous hit in preview.
  Future<Book?> uniqueActiveBookByMd5(String digest) async {
    final rows = await queryList(
      table,
      mapper: Book.fromDb,
      where: 'is_deleted = 0 AND file_md5 = ? COLLATE NOCASE',
      whereArgs: [digest],
      limit: 2,
    );
    return rows.length == 1 ? rows.single : null;
  }

  Future<List<Book>> searchBooks(String keyword,
      {BookSearchField? field}) async {
    final query = keyword.trim();
    if (query.isEmpty) {
      return const [];
    }

    return queryList(
      table,
      mapper: Book.fromDb,
      where: switch (field) {
        BookSearchField.title => 'is_deleted = 0 AND title LIKE ?',
        BookSearchField.author => 'is_deleted = 0 AND author LIKE ?',
        null => 'is_deleted = 0 AND (title LIKE ? OR author LIKE ?)',
      },
      whereArgs: ['%$query%', if (field == null) '%$query%'],
      orderBy: 'update_time DESC',
    );
  }

  Future<List<Book>> selectBooksByIds(List<int> ids) async {
    if (ids.isEmpty) {
      return const [];
    }

    final placeholders = List.filled(ids.length, '?').join(',');
    return rawQueryList(
      'SELECT * FROM $table WHERE is_deleted = 0 AND id IN ($placeholders)',
      arguments: ids,
      mapper: Book.fromDb,
    );
  }

  Future<bool> backfillBookMd5(int bookId, String filePath, String md5) async {
    final rows = await update(
      table,
      {
        'file_md5': md5,
      },
      where: "id = ? AND is_deleted = 0 AND file_path = ? "
          "AND COALESCE(file_md5, '') = ''",
      whereArgs: [bookId, filePath],
    );
    return rows == 1;
  }

  Future<List<Book>> getBooksWithoutMd5() {
    return queryList(
      table,
      mapper: Book.fromDb,
      where: "is_deleted = 0 AND (file_md5 IS NULL OR file_md5 = '')",
      orderBy: 'update_time DESC',
    );
  }
}

final bookDao = BookDao();
