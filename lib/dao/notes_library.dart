import 'package:anx_reader/dao/base_dao.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';

typedef LibraryNote = ({
  Book book,
  BookNote? post,
  int entries,
  int thoughts,
  int marks,
  DateTime latest,
});

/// Collapse posts only for display. A mark at the same address remains a
/// separate annotation. Searching the replies must not truncate the thread.
class NotesLibrary extends BaseDao {
  static const pageSize = 40;

  Future<List<LibraryNote>> page({
    String query = '',
    NotesContentFilter filter = NotesContentFilter.all,
    bool byBook = false,
    bool byTitle = false,
    int offset = 0,
    int limit = pageSize,
  }) async {
    const thought = "n.type GLOB '${BookNote.thoughtPrefix}*'";
    final marks = "n.type IN ('${BookNoteDao.annotationTypes.join("','")}')";
    final include = switch (filter) {
      NotesContentFilter.all => '($thought OR $marks)',
      NotesContentFilter.comments => thought,
      NotesContentFilter.annotations => marks,
    };
    final keyword = query.trim();
    const textMatch = "instr(lower(coalesce(n.reader_note,'')), lower(?1)) > 0";
    // Prefer a search hit, then the newest reply, then the newest post.
    // Keep a deterministic id for ties without requiring SQLite window functions.
    final previewKey = '''
      ${keyword.isEmpty ? '' : "CASE WHEN $textMatch THEN '1' ELSE '0' END ||"}
      CASE WHEN n.type GLOB '${BookNote.thoughtPrefix}*:*:*' THEN '1' ELSE '0' END ||
      coalesce(n.update_time, '') || printf('%020d', n.id)
    ''';
    final having = keyword.isEmpty
        ? ''
        : '''
      HAVING MAX($textMatch OR instr(lower(n.content),lower(?1)) > 0 OR
          instr(lower(n.chapter),lower(?1)) > 0 OR
          instr(lower(b.title),lower(?1)) > 0 OR instr(lower(b.author),lower(?1)) > 0)
    ''';
    final rows = await (await database).rawQuery('''
      WITH groups_ AS (
        SELECT n.book_id, COUNT(*) AS entries, MAX(n.update_time) AS latest,
          CASE WHEN $thought THEN 1 ELSE 0 END AS discussion,
          CAST(substr(MAX($previewKey), -20) AS INTEGER) AS preview_id
        FROM ${BookNoteDao.table} n
        JOIN ${BookDao.table} b ON b.id=n.book_id AND b.is_deleted=0
        WHERE $include
        GROUP BY n.book_id, CASE WHEN $thought AND n.cfi <> '' THEN n.cfi ELSE n.id END
        $having
      )
      SELECT b.*,
        ${byBook ? '''
          MAX(g.latest) AS latest, SUM(g.entries) AS entries,
          SUM(g.discussion) AS thoughts, COUNT(*)-SUM(g.discussion) AS marks
        ''' : '''
          g.latest, g.entries, g.discussion AS thoughts, 1-g.discussion AS marks,
          n.id AS note_id, n.book_id, n.content, n.chapter, n.cfi, n.type,
          n.color, n.reader_note, n.create_time AS note_created, n.update_time AS note_updated
        '''}
      FROM groups_ g JOIN ${BookDao.table} b ON b.id=g.book_id
      ${byBook ? 'GROUP BY b.id' : 'JOIN ${BookNoteDao.table} n ON n.id=g.preview_id'}
      ORDER BY ${byTitle ? 'b.title COLLATE NOCASE, b.id,' : ''}
        latest DESC, b.id DESC ${byBook ? '' : ', n.id DESC'}
      LIMIT ? OFFSET ?
    ''', [if (keyword.isNotEmpty) keyword, limit, offset]);
    return [
      for (final row in rows)
        (
          book: Book.fromDb(row),
          post: byBook
              ? null
              : BookNote.fromDb({
                  ...row,
                  'id': row['note_id'],
                  'create_time': row['note_created'],
                  'update_time': row['note_updated'],
                }),
          entries: row['entries'] as int,
          thoughts: row['thoughts'] as int,
          marks: row['marks'] as int,
          latest: DateTime.parse(row['latest'] as String),
        )
    ];
  }
}
