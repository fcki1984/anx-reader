import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/thought_thread.dart';
import '../input/notes_search_input.dart';

class NoteSearchResult {
  NoteSearchResult({required this.book, required this.note});
  final Book book;
  final BookNote note;

  Map<String, dynamic> toMap() {
    var clipped = false;
    String clip(String value, int max) {
      if (value.length <= max) return value;
      clipped = true;
      return '${String.fromCharCodes(value.runes.take(max))}…';
    }

    return {
      'bookId': book.id,
      'bookTitle': clip(book.title, 160),
      'author': clip(book.author, 120),
      'noteId': note.id,
      'chapter': clip(note.chapter, 180),
      'source': note.isAiThought
          ? 'ai'
          : note.isThought
              ? 'thought'
              : note.hasThought
                  ? 'note'
                  : 'annotation',
      if (!note.isThought) 'mark': note.type,
      if (note.thoughtId != null) 'thoughtId': note.thoughtId,
      if (note.replyTo != null) 'replyTo': note.replyTo,
      'content': clip(note.content, 1000),
      if (note.readerNote != null)
        (note.isAiThought ? 'aiReply' : 'readerNote'):
            clip(note.readerNote!, 1400),
      'cfi': note.cfi,
      'updatedAt': note.updateTime.toIso8601String(),
      if (clipped) 'clipped': true,
    };
  }
}

class NotesRepository {
  const NotesRepository();

  Future<({List<NoteSearchResult> rows, int total})> searchPage(
      NotesSearchInput input, Book? book, NoteSearchKind kind) async {
    final limit = input.resolvedLimit();
    final selected = input.threadNoteId;
    if (selected != null) {
      if (book == null || kind != NoteSearchKind.discussion) {
        throw StateError('A discussion needs one book.');
      }
      final target = await bookNoteDao.selectBookNoteById(selected);
      if (!target.isThought || target.bookId != book.id) {
        throw StateError('Discussion unavailable in this book.');
      }
      final posts = await bookNoteDao.selectBookNotesByBookId(book.id,
          includeThoughts: true, anchors: {target.cfi});
      final thread =
          ThoughtThread(posts.where((post) => post.isThought).toList());
      final current = thread.posts
          .where((n) => n.id == selected && n.type == target.type)
          .single;
      final root = thread.ancestors(current).first;
      final branch = thread.branch(root);
      final ordered = [
        root,
        ...(branch.skip(1).toList()..sort(ThoughtThread.chronological))
      ];
      return (
        rows: [
          for (final n in ordered.skip(input.offset).take(limit))
            NoteSearchResult(book: book, note: n)
        ],
        total: ordered.length
      );
    }
    final page = await bookNoteDao.searchNotePage(
        bookId: book?.id,
        kind: kind.name,
        keyword: input.keyword,
        chapter: input.chapter,
        from: input.from,
        to: input.to,
        limit: limit,
        offset: input.offset);
    final books = book == null
        ? await bookDao
            .selectBooksByIds(page.rows.map((n) => n.bookId).toSet().toList())
        : [book];
    final byId = {for (final b in books) b.id: b};
    return (
      rows: [
        for (final n in page.rows)
          NoteSearchResult(book: byId[n.bookId]!, note: n)
      ],
      total: page.total
    );
  }
}
