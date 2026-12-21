import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n_zh.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/notes/export_notes.dart';
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:anx_reader/service/notes/notes_json.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:csv/csv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l = L10nZhCn();
  final book = Book.mock().copyWith(title: '河岸日记', author: '许闻');
  const first = 'epubcfi(/6/4!/4/2:5)';
  const other = NoteReference(
    bookKey: 'md5:other',
    bookTitle: '渡口的人',
    author: '徐青',
    chapter: '第五章 · 开船',
    cfi: 'pdf-sel:v1:p=26&s=8&e=29',
    content: '钟声响了三次，船仍停在原地。',
  );
  BookNote post(
    String id,
    String text, {
    String? parent,
    bool ai = false,
    String cfi = first,
    NoteReference? reference,
  }) =>
      BookNote(
        bookId: book.id,
        chapter: '第二章 · 雾',
        content: '船已经靠岸。\n她还在听远处的钟声。',
        cfi: cfi,
        type:
            'thought:v1:${ai ? "ai" : "user"}:$id${parent == null ? "" : ":$parent"}',
        color: '408675',
        readerNote: text,
        reference: reference,
        createTime: DateTime.utc(2026, 2, 1),
        updateTime: DateTime.utc(2026, 2, 2),
      );
  final root = post('root', '两处都写到钟声。她在等谁？', reference: other);
  final reply = post('reply', '前一处是抵达，后一处是等待。', ai: true, parent: 'root');
  final follow = post('follow', '我倒觉得两个人都在等。\n一个等人，一个等船。', parent: 'reply');

  test(
      'one passage, named authors, two independent locations and full nested replies',
      () {
    final notes = [follow, reply, root];
    final md = formatNotesMarkdown(book, notes, l);
    expect(md, startsWith('# 河岸日记\n\n*许闻*\n\n## 第二章 · 雾'));
    expect(md, contains('> 船已经靠岸。\n> 她还在听远处的钟声。'));
    expect(first.allMatches(md), hasLength(1));
    expect(md, contains('- **读者**  ${root.readerNote}'));
    expect(md, contains('  **另引 · 渡口的人 · 徐青 · 第五章 · 开船**'));
    expect(md, contains('  > ${other.content}'));
    expect(md, contains('  > `${other.cfi}`'));
    expect(md, contains('\n  - **AI 回复**  ${reply.readerNote}'));
    expect(md, contains('\n    - **读者**  我倒觉得两个人都在等。\n      一个等人，一个等船。'));
    expect(notes, [follow, reply, root]);
  });

  test(
      'honors the selected subset, positions, sibling order and chapter grouping',
      () {
    final sibling = post('sibling', '另一条回复', parent: 'root');
    final mark = post('ordinary', '普通批注', cfi: 'second')
      ..type = 'highlight'
      ..content = '另一处划线。';
    final selected = formatNotesMarkdown(book, [reply, mark], l);
    expect(selected, contains(l.notesExportDetached));
    expect(selected, isNot(contains(root.readerNote!)));
    expect(selected, isNot(contains(other.content)));
    expect('## 第二章'.allMatches(selected), hasLength(2));
    final grouped = formatNotesMarkdown(book, [mark, sibling, root, reply], l,
        mergeChapterHeadings: true);
    expect('## 第二章'.allMatches(grouped), hasLength(1));
    expect(
        grouped.indexOf('普通批注'), lessThan(grouped.indexOf(root.readerNote!)));
    expect(grouped.indexOf(sibling.readerNote!),
        lessThan(grouped.indexOf(reply.readerNote!)));
    expect(grouped, contains('> 另一处划线。'));
  });

  test(
      'imported cycles and IDs at other positions cannot hide or misattach posts',
      () {
    final cycleA = post('a', '甲帖', parent: 'b');
    final cycleB = post('b', '乙帖', parent: 'a');
    final elsewhere = post('another', '丙帖', parent: 'a', cfi: 'elsewhere');
    final md = formatNotesMarkdown(book, [cycleA, cycleB, elsewhere], l);
    for (final text in ['甲帖', '乙帖', '丙帖']) {
      expect(text.allMatches(md), hasLength(1));
    }
    expect(md, contains('${l.notesExportDetached}  丙帖'));
  });

  test(
      'legacy JSON remains readable and missing or malformed references are ignored',
      () {
    final legacy = notesJsonNoteToMap(reply);
    expect(legacy, isNot(contains('reference')));
    for (final reference in [
      null,
      'bad',
      {'v': 1}
    ]) {
      final decoded = NotesJsonPayload.decode(jsonEncode({
        'book': {'title': book.title, 'author': book.author},
        'notes': [
          {...legacy, if (reference != null) 'reference': reference}
        ],
      }));
      expect(decoded.version, 1);
      expect(decoded.notes.single.reference, isNull);
      expect(decoded.notes.single.isAiThought, isTrue);
      expect(decoded.notes.single.replyTo, 'root');
    }
  });

  test('v1 JSON survives duplicate imports and a local book ID change',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final folder = await Directory.systemTemp.createTemp('anx-export-');
    testDocumentsPathOverride = folder.path;
    testCacheDirOverride = folder;
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await folder.delete(recursive: true);
    });
    await Directory('${folder.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final partial = buildNotesJsonExport(book, [reply]).encodePretty();
    expect(partial, isNot(contains(root.readerNote!)));
    expect(partial, isNot(contains(other.content)));
    final alone = NotesJsonPayload.decode(partial).notes;
    await applyNotesJsonImport(book.copyWith(id: 7), alone);
    final imported =
        (await bookNoteDao.selectBookNotesByBookId(7, includeThoughts: true))
            .single;
    expect(imported.replyTo, 'root');
    expect(imported.thoughtId, 'reply');
    expect(imported.cfi, first);
    expect(imported.isAiThought, isTrue);
    final payload = buildNotesJsonExport(book, [reply, root, follow]);
    final decoded = NotesJsonPayload.decode(payload.encodePretty());
    final destination = book.copyWith(id: 7);
    for (var i = 0; i < 2; i++) {
      final counts = await applyNotesJsonImport(destination, decoded.notes);
      expect(counts, (
        added: i == 0 ? 2 : 0,
        updated: 0,
        duplicates: i == 0 ? 1 : 3,
        unlocated: 0
      ));
    }
    final saved =
        await bookNoteDao.selectBookNotesByBookId(7, includeThoughts: true);
    expect(saved, hasLength(3));
    final restored = saved.singleWhere((n) => n.thoughtId == 'root');
    expect(restored.cfi, first);
    expect(restored.reference?.toJson(), other.toJson());
    expect(restored.content, root.content);
    expect(saved.singleWhere((n) => n.isAiThought).replyTo, restored.thoughtId);
    expect(saved.singleWhere((n) => n.thoughtId == 'follow').replyTo, 'reply');
    expect(buildNotesJsonExport(destination, saved).toJson()['notes'],
        unorderedEquals(payload.toJson()['notes'] as List));

    final mark = post('mark', '我的批注')..type = 'highlight';
    final bookmark = post('bookmark', '')
      ..type = 'bookmark'
      ..color = '0.25';
    final invalid = [
      post('missing', '空位置', cfi: ' '),
      post('bad', '错误位置', cfi: 'epubcfi(broken)'),
      post('wrong-format', '跨格式', cfi: 'pdf-sel:v1:p=3&s=2&e=5'),
    ];
    final mixed = await applyNotesJsonImport(
        destination, [mark, bookmark, mark, reply, ...invalid]);
    expect(mixed, (added: 2, updated: 0, duplicates: 2, unlocated: 3));
    mark.color = 'FFD700';
    final repeated =
        await applyNotesJsonImport(destination, [mark, bookmark, mark]);
    expect(repeated, (added: 0, updated: 1, duplicates: 2, unlocated: 0));
    final marks = await bookNoteDao.selectBookNotesByBookId(destination.id);
    expect(marks, hasLength(2));
    expect(marks.singleWhere((n) => n.type == 'highlight').color, 'FFD700');
    expect(marks.singleWhere((n) => n.type == 'bookmark').color, '0.25');
    final protected = marks.singleWhere((n) => n.type == 'highlight');
    await ThoughtConflicts.put(await bookNoteDao.database, protected.id!,
        destination.id, protected.type, '{}');
    mark.readerNote = '不能覆盖';
    await expectLater(
        applyNotesJsonImport(destination, [
          post('rolledBack', '不能留下'),
          mark,
        ]),
        throwsA(isA<PendingThoughtReview>()));
    final unchanged = await bookNoteDao.selectBookNotesByBookId(destination.id,
        includeThoughts: true);
    expect(unchanged, hasLength(5));
    expect(
        unchanged.singleWhere((n) => n.type == 'highlight').readerNote, '我的批注');
    final pdf = destination.copyWith(id: 8, filePath: 'book.pdf');
    expect(
        await applyNotesJsonImport(pdf, [
          post('pdf', '文本', cfi: 'pdf-sel:v1:p=3&s=2&e=5'),
          post('pdf-bad', '位置无效', cfi: 'pdf-sel:v1:p=0&s=2&e=5'),
          post('pdf-region', '区域', cfi: 'pdf-rect:v1:p=1&r=0.1,0.2,0.8,0.9'),
          post('pdf-page', '页码', cfi: 'epubcfi(/6/10)'),
          post('ai', '整书笔记', cfi: 'ai-note:123')..type = 'highlight',
        ]),
        (added: 4, updated: 0, duplicates: 0, unlocated: 1));
  });

  test(
      'CSV preserves legacy columns and only extends rows with a second passage',
      () {
    final legacy =
        const CsvToListConverter().convert(formatNotesCsv(book, [reply]));
    expect(legacy.first, hasLength(9));
    final extended =
        const CsvToListConverter().convert(formatNotesCsv(book, [reply, root]));
    expect(extended.first.take(9), legacy.first);
    expect(extended[1].take(9), legacy[1]);
    expect(extended[2].skip(9), [
      first,
      other.bookTitle,
      other.author,
      other.chapter,
      other.content,
      other.cfi
    ]);
  });
}
