import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/note_lookup.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late NoteLookup ordinary, mine, discussion;
  final key = comicKey(1);
  void add(String id,
      {String type = 'highlight',
      String chapter = '返程',
      String text = '雪龙',
      String when = '2026-03-15T20:01:00Z',
      bool deleted = false,
      String? book}) {
    final hlc = app.db.nextServerHlc(nodeId: 'test');
    app.db.upsertMergedNoteInTxn(
        SyncNoteRecord(
            noteKey: id,
            bookKey: book ?? key,
            cfi: 'cbz:1:4:5:0',
            type: type,
            content: '摘录 $id',
            chapter: chapter,
            color: '66CCFF',
            styleHlc: hlc,
            readerNote: text,
            readerNoteHlc: hlc,
            createTimeIso: when,
            updateTimeIso: when,
            isDeleted: deleted,
            deleteHlc: hlc),
        sourceDevice: 'test');
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('book-note-lookup-');
    app = AnxCloudApp(dataDir: dir.path);
    await seedShelf(app, count: 2);
    final book = app.db.getBook(key)!;
    ordinary = NoteLookup(app.db, book, [], utcOffsetMinutes: 480);
    mine = NoteLookup(app.db, book, [], thoughts: true);
    discussion = NoteLookup(app.db, book, [], thoughts: true, replies: true);
    await app.db.writeTxn(() {
      add('a', type: 'thought:v1:me:local', text: '个人看法');
      add('reply',
          type: 'thought:v1:ai:answer:local',
          text: '来信的回复',
          when: '2026-03-16T01:00:00Z');
      add('other', type: 'thought:v1:user:other', text: '另一栋楼');
      add('accidental', type: 'thought:v1:unknown:other', text: '不可见身份');
      add('foreign', book: comicKey(2), text: '另一命中');
      add('gone', deleted: true, text: '已删私密');
      add('regular', text: '日记中的观察');
    });
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  test(
      'the schema and SQL both respect the one-turn scope, including mixed native and web authors',
      () async {
    final tool = ordinary.tool;
    expect(jsonEncode(tool.schema), isNot(contains('thread')));
    final rows = await tool.invoke({});
    expect(rows['total'], 3);
    expect(jsonEncode(rows), contains('日记中的观察'));
    expect(
        jsonEncode(rows),
        isNot(anyOf(contains('个人看法'), contains('来信的回复'), contains('另一命中'),
            contains('已删私密'))));
    for (final invalid in [
      {'kind': 'thoughts'},
      {'kind': 'all'},
      {'kind': 'discussion'},
      {'scope': 'library'},
      {'thread': 'foreign'},
      {'bookKey': comicKey(2)},
      {'chapter': 7},
      {'from': '2026-02-29'},
      {'from': '2026-04-04', 'to': '2026-04-03'},
      {'offset': -1},
      {'limit': 51},
      {'offset': 0.1}
    ]) {
      await expectLater(tool.invoke(invalid), throwsFormatException);
    }
    final personal = await mine.tool.invoke({'kind': 'thoughts'});
    expect(personal['total'], 4);
    expect(personal['complete'], true);
    expect(jsonEncode(personal), contains('个人看法'));
    expect(jsonEncode(personal), contains('水位为什么变了'));
    expect(jsonEncode(personal), isNot(contains('来信的回复')));
    expect((await mine.lookup({'kind': 'all'}))['total'], 7);
    await expectLater(
        mine.tool.invoke({'kind': 'discussion'}), throwsFormatException);
    expect((await ordinary.lookup({'kind': 'bookmarks'}))['total'], 1);
  });

  test(
      'only an actual key from this turn opens one root and its replies; conflicts are skipped',
      () async {
    final tool = discussion.tool;
    await expectLater(tool.invoke({'thread': 'a'}), throwsFormatException);
    final first = await tool.invoke({'query': '来信的回复', 'kind': 'discussion'});
    expect(first['total'], 1);
    expect(first['notes'].single['author'], 'AI 回复');
    expect(first['notes'].single['noteKey'], 'reply');
    final opened = await tool.invoke({'thread': 'reply'});
    expect(opened['notes'].map((m) => m['noteKey']), ['a', 'reply']);
    expect(opened['complete'], true);
    expect(discussion.citations.length, 2);
    final conflict =
        await tool.invoke({'kind': 'discussion', 'chapter': '山中来信'});
    expect(conflict['total'], 3);
    expect(conflict['complete'], false);
    expect(conflict['skippedOrShortened'], 1);
    expect(jsonEncode(conflict), isNot(contains('从溪水看时间')));
    await expectLater(
        tool.invoke({'thread': 'reply', 'query': '返程'}), throwsFormatException);
  });

  test(
      'date filters include the reader’s last local day, partial chapters and literal wildcards',
      () async {
    final lookup = ordinary.lookup;
    expect(
        (await lookup({
          'kind': 'notes',
          'chapter': '程',
          'from': '2026-03-16',
          'to': '2026-03-16'
        }))['total'],
        1);
    expect((await lookup({'kind': 'notes', 'to': '2026-03-15'}))['total'], 0);
    expect((await lookup({'query': '%'}))['total'], 0);
    expect(
        (await lookup({
          'from': '2026-03-15T18:00:00Z',
          'to': '2026-03-15T20:01:00Z'
        }))['total'],
        1);
  });

  test(
      'coverage tracks holes and overlapping pages, invalidates on change, and never cites withheld excerpts',
      () async {
    await app.db.writeTxn(() {
      for (int i = 0; i < 60; i++) add('s$i');
    });
    Future<Document> page(int start) =>
        ordinary.tool.invoke({'query': '雪龙', 'offset': start, 'limit': 30});
    expect((await page(30))['resumeOffset'], 0);
    final middle = await page(16);
    expect(middle['covered'], 44);
    expect(middle['total'], 60);
    expect(middle['complete'], false);
    final end = await page(0);
    expect(end['complete'], true);
    expect(ordinary.citations.length, 60);
    await app.db.writeTxn(() {
      add('newer');
    });
    expect((await page(30))['resumeOffset'], 0);
    await app.db.writeTxn(() {
      for (int i = 0; i < 25; i++) add('long$i', text: '紫💡' * 1480);
    });
    final before = ordinary.citations.length;
    final large = await ordinary.lookup({'limit': 50, 'query': '紫'});
    expect(large['returned'], inInclusiveRange(1, 24));
    expect(ordinary.citations.length - before, large['returned']);
    expect(
        large['shortened'] ?? large['skippedOrShortened'], large['returned']);
    expect(large['complete'], false);
    expect(large['nextOffset'], large['returned']);
    expect(large['notes'].last['excerpt'], endsWith('…'));
    expect(jsonEncode(large), isNot(contains('\uFFFD')));
  });

  test('rechecks book liveness after access was granted', () async {
    app.db.db.execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [key]);
    await expectLater(
        ordinary.lookup({}), throwsA(isA<ConversationConflict>()));
  });
}
