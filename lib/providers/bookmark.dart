import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:sqflite/sqflite.dart';

part 'bookmark.g.dart';

@Riverpod(keepAlive: true)
class Bookmark extends _$Bookmark {
  @override
  Future<List<BookmarkModel>> build(int bookId) async {
    final db = await DBHelper().database;
    final List<Map<String, dynamic>> maps = await db.query('tb_notes',
        where: 'type = ? AND book_id = ?', whereArgs: ['bookmark', bookId]);

    return bookmarksFromRows(maps);
  }

  void refreshBookmarks() {
    ref.invalidateSelf();
  }

  Future<BookmarkModel> addBookmark(BookmarkModel bookmark) async {
    final db = await DBHelper().database;

    final List<Map<String, dynamic>> maps = await db.query('tb_notes',
        where: "type='bookmark' AND cfi = ? AND book_id = ?",
        whereArgs: [bookmark.cfi, bookId]);
    if (maps.isEmpty) {
      int id = await db.insert(
        'tb_notes',
        bookmark.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      SyncDirtyTracker.instance.markCoreDirty(bookId: bookId);
      bookmark = bookmark.copyWith(id: id);
      List<BookmarkModel> newState = [
        ...state.valueOrNull ?? [],
        bookmark,
      ];

      newState.sort((a, b) => a.percentage.compareTo(b.percentage));
      state = AsyncData(newState);
    }

    return bookmark;
  }

  Future<void> removeBookmark({int? id, String? cfi}) async {
    assert(id != null || cfi != null, 'Either id or cfi must be provided');
    assert(!(id != null && cfi != null),
        'Only one of id or cfi should be provided');

    try {
      final bookmarks = state.valueOrNull ?? await future;
      final target = bookmarks.firstWhere(
        (b) => id == null ? b.cfi == cfi : b.id == id,
      );
      id = target.id;
      cfi = target.cfi;

      final db = await DBHelper().database;
      final count = await db.delete('tb_notes',
          where: "id = ? AND book_id = ? AND cfi = ? AND type = 'bookmark'",
          whereArgs: [id, bookId, cfi]);
      if (count == 0) {
        refreshBookmarks();
        return;
      }
      SyncDirtyTracker.instance.markCoreDirty(bookId: bookId);

      var newState = state.valueOrNull?.where((b) => b.id != id).toList() ?? [];
      state = AsyncData(newState);
      final activeReader = ActiveReaderRegistry.current;
      if (activeReader != null) {
        if (activeReader.book.id == bookId) {
          activeReader.removeAnnotation(cfi, id: id, type: 'bookmark');
        }
      } else {
        final player = epubPlayerKey.currentState;
        if (player != null && player.widget.book.id == bookId) {
          player.removeAnnotation(cfi, id: id, type: 'bookmark');
        }
      }
    } catch (e) {
      AnxLog.info('Bookmark already removed: $e');
    }
  }
}

// A pre-fix Web bookmark may contain a highlight swatch (66CCFF). Keep
// its exact anchor and sort unknown progress after all measured positions.
List<BookmarkModel> bookmarksFromRows(List<Map<String, Object?>> rows) {
  return rows.map((row) {
    final raw = row['color'].toString();
    final value = RegExp(r'^\d(?:\.\d+)?(?:[eE][+-]?\d+)?$').hasMatch(raw)
        ? double.tryParse(raw)
        : null;
    return BookmarkModel(
      id: row['id'] as int?,
      bookId: row['book_id'] as int,
      content: row['content'] as String,
      cfi: row['cfi'] as String,
      percentage: value != null && value >= 0 && value <= 1 ? value : double.nan,
      chapter: row['chapter'] as String,
      createTime: DateTime.parse(row['create_time'] as String),
      updateTime: DateTime.parse(row['update_time'] as String),
    );
  }).toList()
    ..sort((a, b) => a.percentage.compareTo(b.percentage));
}
