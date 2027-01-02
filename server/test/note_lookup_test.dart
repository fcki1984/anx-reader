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
    await seedShelf(app, count: 3);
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
    expect(tool.description, isNot(contains('"discussion"')));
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
      {'limit': 0},
      {'limit': null},
      {'offset': null},
      {'part': -1},
      {'part': 1.1},
      {'part': 1, 'offset': 99},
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

  test('tied legacy links are resolved before paginating a passage', () async {
    await app.db.writeTxn(() {
      add('z-post', type: 'thought:v1:user:post', when: '2021-01-01');
      add('y-answer', type: 'thought:v1:ai:answer2:post', when: '2021-01-01T00:00:00Z');
      add('x-followup', type: 'thought:v1:me:followup:answer2', when: '2021-01-01');
    });
    final tool = discussion.tool;
    await tool.invoke({'query': '摘录 x-followup'});
    for (final (offset, key) in ['z-post', 'y-answer', 'x-followup'].indexed) {
      final result = await tool.invoke(
          {'thread': 'x-followup', 'offset': offset, 'limit': 1});
      expect(result['notes'].single['noteKey'], key);
      expect(result['resumeOffset'], offset + 1);
    }
  });

  test(
      'only an actual key from this turn opens every message at one passage; conflicts are skipped',
      () async {
    final tool = discussion.tool;
    await expectLater(tool.invoke({'thread': 'a'}), throwsFormatException);
    final first = await tool.invoke({'query': '来信的回复', 'kind': 'discussion'});
    expect(first['total'], 1);
    expect(first['notes'].single['author'], 'AI 回复');
    expect(first['notes'].single['noteKey'], 'reply');
    final opened = await tool.invoke({'thread': 'reply'});
    expect(opened['notes'].map((m) => m['noteKey']), ['root', 'child', 'a', 'other', 'reply']);
    expect(opened['complete'], false);
    expect(opened['unavailable'], 1);
    expect(discussion.citations.length, 5);
    final conflict =
        await tool.invoke({'kind': 'discussion', 'chapter': '山中来信'});
    expect(conflict['total'], 3);
    expect(conflict['complete'], false);
    expect(conflict['skippedOrShortened'], 1);
    expect(conflict['unavailable'], 1);
    expect(conflict['remaining'], 0);
    expect(conflict['resumeOffset'], isNull);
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

  test(
      'library targets an active edition and accounts for every long AI reply and bookmark',
      () async {
    final other = comicKey(2);
    final title = '${'同名书' * 200}末';
    await app.db.writeTxn(() {
      app.db.db.execute('UPDATE books SET title=?', [title]);
      for (final (index, book) in [key, other].indexed) {
        add('parent-$index',
            book: book, type: 'thought:v1:user:parent', text: '楼主$index');
        add('child-$index',
            book: book,
            type: 'thought:v1:ai:child:parent',
            text: '回复$index${'海🌊' * 1500}末字');
        add('child-extra-$index',
            book: book,
            type: 'thought:v1:ai:extra:parent',
            text: '再答$index 末字');
        add('bookmark-$index',
            book: book, type: 'bookmark', text: '书签$index${'远' * 1400}末字');
      }
    });
    final lookup = NoteLookup.library(app.db, [], check: () {});
    final all = await lookup.lookup({'query': '末字'});
    expect(all['total'], 6);
    expect(all['notes'].map((m) => m['bookKey']).toSet(), {key, other});
    expect(all['notes'].every((m) => m['bookTitle'] == title), true);
    for (final kind in ['bookmarks', 'aiReplies']) {
      final filters = {'bookKey': other, 'query': '末字', 'kind': kind};
      var page = await lookup.lookup(filters);
      expect(page['complete'], false);
      expect(page['total'], kind == 'bookmarks' ? 1 : 2);
      final returned = StringBuffer();
      var calls = 0;
      while (true) {
        for (final row in page['notes']) {
          expect(row['bookKey'], other);
          expect(row['author'], kind == 'bookmarks' ? '书签' : 'AI 回复');
          returned.write(row['excerpt']);
        }
        if (page['hasMore'] == false) break;
        expect(++calls, lessThan(5));
        page = await lookup.lookup({
          ...filters,
          'offset': page['resumeOffset'],
          'part': page['resumePart'] ?? 0,
        });
      }
      expect(page['complete'], true);
      expect(page['covered'], page['total']);
      expect('末字'.allMatches(returned.toString()), hasLength(page['total']));
    }
    final thread = await lookup.lookup({'thread': 'child-1', 'bookKey': other});
    expect(thread['total'], 3);
    expect(thread['notes'].every((row) => row['bookKey'] == other), true);
    await expectLater(lookup.lookup({'thread': 'child-1', 'bookKey': key}),
        throwsFormatException);
    await expectLater(
        lookup.lookup({'bookKey': 'missing'}), throwsFormatException);
    await expectLater(
        ordinary.lookup({'kind': 'aiReplies'}), throwsFormatException);
    await expectLater(
        mine.lookup({'kind': 'aiReplies'}), throwsFormatException);
    await expectLater(
        discussion.lookup({'bookKey': other}), throwsFormatException);
    app.db.db
        .execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [other]);
    await expectLater(lookup.lookup({'bookKey': other}), throwsFormatException);
    expect((await lookup.lookup({'query': '末字'}))['total'], 3);
    expect((await lookup.lookup({'query': '未出现'}))['complete'], true);
  });

  test('1400, 1401 and 1402 code points retain exact terminal matches',
      () async {
    for (final length in [1400, 1401, 1402]) {
      final id = 'boundary-$length';
      final suffix = '\n摘录：摘录 $id';
      const prefix = '读者笔记：';
      final body = '🌊' * (length - prefix.length - suffix.length);
      await app.db.writeTxn(() => add(id, text: body));
      final result = await ordinary.lookup({'query': id});
      final excerpt = result['notes'].single['excerpt'] as String;
      expect(result['complete'], length == 1400);
      expect(result['hasMore'], length > 1400);
      if (length == 1400) {
        expect(excerpt, prefix + body + suffix);
      } else {
        final tail =
            await ordinary.lookup({'query': id, 'part': result['resumePart']});
        expect(tail['complete'], true);
        expect(
            excerpt.substring(0, excerpt.length - 1) +
                tail['notes'].single['excerpt'],
            prefix + body + suffix);
      }
    }
  });

  test('one hidden character is partial and can be retrieved exactly',
      () async {
    const id = 'boundary';
    const prefix = '读者笔记：';
    const suffix = '\n摘录：摘录 $id';
    final full = prefix + '边' * (1401 - prefix.length - suffix.length) + suffix;
    await app.db.writeTxn(() {
      add(id, text: full.substring(prefix.length, full.length - suffix.length));
    });
    final first =
        await ordinary.tool.invoke({'query': '边' * 600, 'limit': 120});
    expect(first['complete'], false);
    expect(first['skippedOrShortened'], 1);
    expect(first['remaining'], 1);
    expect(first['covered'], 0);
    expect(first['resumeOffset'], 0);
    expect(first['resumePart'], 1);
    final firstNote = first['notes'].single;
    expect(firstNote['shortened'], true);
    expect(firstNote['excerpt'].length, full.length);
    final next = await ordinary.tool.invoke({
      'query': '边' * 600,
      'offset': first['resumeOffset'],
      'part': first['resumePart'],
    });
    expect(next['complete'], true);
    expect(next['skippedOrShortened'], 0);
    expect(next['covered'], 1);
    expect(next.containsKey('resumeOffset'), false);
    final lastNote = next['notes'].single;
    expect(lastNote['excerpt'], 'y');
    expect(firstNote['excerpt'].substring(0, 1400) + lastNote['excerpt'], full);
    expect(ordinary.citations.map((c) => c['index']), [1, 2]);
    expect(ordinary.citations.last['excerpt'], lastNote['excerpt']);
  });

  test('out-of-order Unicode parts keep holes until every part is received',
      () async {
    final text = '汤💡' * 1500;
    await app.db.writeTxn(() => add('unicode', text: text));
    Future<Document> part(int n) =>
        ordinary.tool.invoke({'query': '汤💡', 'part': n});
    final end = await part(2);
    expect(end['complete'], false);
    expect(end['resumePart'], 0);
    final first = await part(0);
    expect(first['complete'], false);
    expect(first['resumePart'], 1);
    expect(first['notes'].single['nextPart'], 1);
    await expectLater(part(3), throwsFormatException);
    expect(ordinary.citations, hasLength(2));
    final middle = await part(1);
    expect(middle['complete'], true);
    expect(middle['covered'], 1);
    expect(middle['skippedOrShortened'], 0);
    expect(middle['resumeOffset'], isNull);
    final again = await part(0);
    expect(again['complete'], true);
    expect(again['notes'].single['index'], first['notes'].single['index']);
    expect(ordinary.citations, hasLength(3));
    final reassembled = [first, middle, end].map((page) {
      final item = page['notes'].single;
      final excerpt = item['excerpt'] as String;
      return item['shortened'] == true
          ? excerpt.substring(0, excerpt.length - 1)
          : excerpt;
    }).join();
    expect(reassembled, '读者笔记：$text\n摘录：摘录 unicode');
    expect(jsonEncode(ordinary.citations), isNot(contains('\uFFFD')));
  });

  test('a new version cannot inherit previously read parts', () async {
    await app.db.writeTxn(() => add('version', text: '版本甲' * 500));
    final first = await ordinary.lookup({'query': '版本'});
    expect(first['resumePart'], 1);
    await app.db.writeTxn(() {
      final previous = app.db.getNote('version')!.record;
      final stamp =
          app.db.nextServerHlc(nodeId: 'test', observe: previous.maxHlc);
      app.db.upsertMergedNoteInTxn(
          previous.withHistory(previous.history.write(stamp, '版本乙' * 500)),
          sourceDevice: 'test');
    });
    final tail = await ordinary.lookup({'query': '版本', 'part': 1});
    expect(tail['complete'], false);
    expect(tail['resumePart'], 0);
    expect(tail['notes'].single['excerpt'], contains('版本乙'));
    final revised = await ordinary.lookup({'query': '版本'});
    expect(revised['complete'], true);
    expect(revised['notes'].single['excerpt'], contains('版本乙'));
    expect(revised['notes'].single['index'],
        isNot(first['notes'].single['index']));
  });

  test('a long chapter remains available in the paged evidence', () async {
    final chapter = '合成章节' * 200;
    await app.db.writeTxn(() => add('longChapter', chapter: chapter));
    final page = await ordinary.lookup({'chapter': chapter});
    expect(page['complete'], true);
    expect(page['notes'].single['excerpt'], contains(chapter));
  });

  test(
      'changing a library result with the same count and latest version '
      'invalidates coverage', () async {
    final other = comicKey(2), restored = comicKey(3);
    await app.db.writeTxn(() {
      add('old', book: other, text: '快照甲');
      add('new', book: restored, text: '快照乙');
      add('common', text: '快照丙', when: '2026-03-17T00:00:00Z');
      app.db.db.execute(
          'UPDATE books SET is_deleted=1 WHERE book_key=?', [restored]);
    });
    final lookup = NoteLookup.library(app.db, [], check: () {});
    Future<Document> page(int offset) =>
        lookup.lookup({'query': '快照', 'offset': offset, 'limit': 1});
    final old = await page(1);
    expect(old['notes'].single['excerpt'], contains('快照甲'));
    app.db.db.execute(
        'UPDATE books SET is_deleted=(book_key=?) WHERE book_key IN (?,?)',
        [other, other, restored]);
    final first = await page(0);
    expect(first['total'], old['total']);
    expect(first['complete'], false);
    expect(first['resumeOffset'], 1);
    final next = await page(1);
    expect(next['notes'].single['excerpt'], contains('快照乙'));
    expect(next['complete'], true);
  });

  test('large requested pages can be resumed across more than eight reads',
      () async {
    await app.db.writeTxn(() {
      for (var i = 0; i < 80; i++) {
        add('many-$i', text: '多轮');
      }
    });
    for (var i = 0; i < 9; i++) {
      final page = await ordinary.tool.invoke({
        'query': '多轮',
        'offset': i,
        'limit': 1,
      });
      expect(page['covered'], i + 1);
      expect(page['resumeOffset'], i + 1);
    }
    final rest = await ordinary.tool.invoke({
      'query': '多轮',
      'offset': 9,
      'limit': 100,
    });
    expect(rest['returned'], greaterThan(50));
    expect(rest['complete'], true);
    expect(rest['covered'], 80);
    expect(ordinary.citations, hasLength(80));
  });
}
