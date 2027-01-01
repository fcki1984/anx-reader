import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  const groups = 'bookshelf_organize', tags = 'apply_book_tags';
  final a = comicKey(1), b = comicKey(2), c = comicKey(3);
  const sessionId = 'synthetic-plan';
  late Directory dir;
  late AnxCloudApp app;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('shelf-plan-');
    app = AnxCloudApp(dataDir: dir.path);
    await seedShelf(app, count: 3);
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  int writes() => app.db.db.select('SELECT total_changes() AS n').single['n'];
  Future<Json> draft(String name, List<Json> changes, {String? scope}) async {
    final tools = <String, ReaderTool>{}, plans = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: sessionId,
        grants: {name},
        bookKey: scope,
        proposals: plans);
    expect(tools.keys, [name]);
    final before = writes();
    try {
      final result = await tools[name]!
          .invoke(jsonEncode({'atomic': true, 'changes': changes}));
      expect(result, {'requiresConfirmation': true, 'count': 1});
      expect(plans.single['shelfBatch'], true);
      return jsonDecode(jsonEncode(plans.single));
    } finally {
      expect(writes(), before,
          reason: 'even a preview that fails must be entirely read-only');
    }
  }

  Future<void> apply(Json plan) => app.db.writeTxn(() {
        applyReadingProposal(app.db, plan,
            deviceId: 'synthetic',
            sessionId: sessionId,
            session: {'id': sessionId});
      });
  Json move(String k, String name) =>
      {'action': 'move', 'bookKey': k, 'name': name};
  Json ungroup(String k) => {'action': 'ungroup', 'bookKey': k};
  Json set(String k, List<String> names) =>
      {'action': 'set', 'bookKey': k, 'tags': names};
  const cleanup = {'action': 'deleteEmpty', 'name': '连载'};
  String folder(String k) => app.db.getBook(k)!.record.groupKey;
  String id(String name) => SyncKeyBuilder.groupKey(id: 1, name: name);
  Set<String> links(String k) => app.db.getBook(k)!.tagKeys.toSet();
  String tag(String name) => SyncKeyBuilder.tagKey(name);

  test(
      'read-only lookup is opt-in and folder-only results omit books, tags and manual order',
      () async {
    final grants = {groups, tags};
    final tools = <String, ReaderTool>{};
    void install() => addLibraryTools(tools, fts: app.fts, grants: grants);
    install();
    expect(tools, isEmpty);
    grants.addAll(['bookshelf_lookup', 'tags_list', 'books_tags_list']);
    install();
    final before = writes();
    final result = await tools['bookshelf_lookup']!
        .invoke({'foldersOnly': true, 'limit': 1});
    expect(result['folders'].single, {
      'name': '连载',
      'groupKey': id('连载'),
      'parentKey': 'group:root',
      'shelf': 'comic'
    });
    expect(jsonEncode(result), isNot(contains('山居手记')));
    grants.remove('books_tags_list');
    await expectLater(
        tools['query_tags']!.invoke({
          'bookKeys': [a]
        }),
        throwsFormatException);
    expect((await tools['query_tags']!.invoke({}))['tags'], isEmpty);
    grants.clear();
    await expectLater(
        tools['bookshelf_lookup']!.invoke({}), throwsFormatException);
    expect(writes(), before);
  });
  test(
      'organize rejects the opposite shelf, unassigned targets and cross-shelf name capture',
      () async {
    for (final name in ['books', 'empty']) {
      await app.db.writeTxn(() {
        app.db.upsertMergedGroupInTxn(
            SyncGroupRecord(
                groupKey: id(name),
                name: name,
                parentKey: 'group:root',
                shelf: name == 'books' ? 'book' : null,
                isDeleted: false,
                hlc: app.db.nextServerHlc()),
            sourceDevice: 'fixture');
      });
      await expectLater(draft(groups, [move(a, name)]), throwsFormatException);
    }
    app.db.db.execute(
        "UPDATE books SET format='epub', group_key='group:root' WHERE book_key=?",
        [c]);
    await expectLater(
        draft(groups, [move(a, 'A'), move(c, 'a')]), throwsFormatException);
    await expectLater(
        draft(groups, [
          {'action': 'rename', 'name': '连载', 'newName': 'New'},
          move(c, 'New'),
        ]),
        throwsFormatException);
    expect(folder(a), id('连载'));
    expect(folder(c), 'group:root');
    final tools = <String, ReaderTool>{};
    addLibraryTools(tools, fts: app.fts, grants: {'bookshelf_lookup'});
    final result = await tools['bookshelf_lookup']!
        .invoke({'foldersOnly': true, 'format': 'cbz'});
    expect(result['folders'].map((f) => f['name']), ['连载']);
    addLibraryTools(tools,
        fts: app.fts, grants: {'bookshelf_lookup'}, bookKey: c);
    final scoped = await tools['bookshelf_lookup']!
        .invoke({'foldersOnly': true, 'format': 'cbz'});
    expect(scoped['folders'].map((f) => f['name']), ['books']);
  });

  test('mixed rename and cleanup previews explicitly warn both shelves',
      () async {
    app.db.db.execute("UPDATE books SET format='epub' WHERE book_key=?", [c]);
    final rename = await draft(groups, [
      {'action': 'rename', 'name': '连载', 'newName': 'Shared'}
    ]);
    expect(rename['after'], contains('同时影响书籍和漫画'));
    final remove =
        await draft(groups, [cleanup, ungroup(a), ungroup(b), ungroup(c)]);
    expect(remove['after'], contains('同时影响书籍和漫画'));
  });

  test(
      'move, create once, ungroup and cleanup after moves as one receipt; concurrent progress survives',
      () async {
    final plan = await draft(
        groups, [cleanup, move(a, '山水'), move(b, '山水'), ungroup(c)]);
    expect(plan['after'].split('\n'), hasLength(5));
    expect(plan['after'], contains('删除移空后的文件夹'));
    expect(
        app.db
            .listGroups()
            .where((g) => g.groupKey != 'group:root')
            .map((g) => g.name),
        ['连载']);
    await app.db.writeTxn(() {
      final old = app.db.getBook(b)!.record;
      app.db.upsertMergedBookInTxn(
          old.copyWith(
              readingPercentage: .8,
              lastReadPosition: 'cbz:1:4:5:0',
              progressHlc: app.db
                  .nextServerHlc(nodeId: 'phone', observe: old.progressHlc)),
          sourceDevice: 'phone');
    });
    await apply(plan);
    expect(folder(a), id('山水'));
    expect(folder(b), folder(a));
    expect(folder(c), 'group:root');
    expect(app.db.getBook(b)!.record.readingPercentage, .8);
    expect(app.db.getBook(a)!.noteCount, 5);
    expect(
        app.db
            .listGroups()
            .where((g) => g.groupKey != 'group:root')
            .map((g) => g.name),
        ['山水']);
    await expectLater(apply(plan), throwsFormatException);
    await apply(await draft(groups, [
      move(c, '新山水'),
      {'action': 'rename', 'name': '山水', 'newName': '新山水'}
    ]));
    for (final k in [a, b, c]) expect(folder(k), id('新山水'));
  });
  test(
      'one atomic plan may contain more than twenty tag definitions and assignments',
      () async {
    final names = [for (var index = 0; index < 32; index++) '书签-$index'];
    final plan = await draft(tags, [
      for (final name in names) {'action': 'create', 'name': name},
      set(a, names),
    ]);
    expect(plan['state'], 'pending');
    expect(app.db.listTags(), isEmpty);
    await apply(plan);
    expect(app.db.listTags().map((t) => t.name), unorderedEquals(names));
    expect(links(a), names.map(tag).toSet());
    expect(links(b), isEmpty);
    await expectLater(apply(plan), throwsFormatException);
  });

  test(
      'no partial plan, no wrong book or grant, no occupied cleanup, deleted or changed targets',
      () async {
    for (final changes in [
      [move(a, '书房'), ungroup(a)],
      [move(a, '书房'), cleanup],
      [move(a, '书房'), move('missing', '书房')],
      [
        move(a, '书房'),
        {'action': 'deleteEmpty', 'name': '书房'}
      ],
      [for (int i = 0; i < 21; i++) move(a, '书房')],
    ]) {
      await expectLater(draft(groups, changes), throwsFormatException);
    }
    await expectLater(
        draft(groups, [move(b, '书房')], scope: a), throwsFormatException);
    await expectLater(
        draft(
            tags,
            [
              set(a, ['书房'])
            ],
            scope: a),
        throwsFormatException);
    final plans = <Json>[], tools = <String, ReaderTool>{}, grants = {groups};
    addProposalTools(tools,
        db: app.db, sessionId: sessionId, grants: grants, proposals: plans);
    grants.clear();
    await expectLater(
        tools[groups]!.invoke({
          'atomic': true,
          'changes': [move(a, '新组')]
        }),
        throwsFormatException);
    expect(plans, isEmpty);
    final plan = await draft(groups, [move(a, '新组'), ungroup(b)]);
    for (final edit in [
      {'after': 'fake'},
      {'shelfBatch': false},
      {'state': 'cancelled'},
      {'sessionId': 'other'}
    ]) {
      await expectLater(apply({...plan, ...edit}), throwsFormatException);
    }
    await apply(await draft(groups, [ungroup(b)]));
    await expectLater(apply(plan), throwsFormatException);
    expect(folder(a), id('连载'));
    expect(
        app.db
            .listGroups()
            .where((g) => g.groupKey != 'group:root')
            .map((g) => g.name),
        ['连载']);
    app.db.db.execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [c]);
    await expectLater(draft(groups, [move(c, '新组')]), throwsFormatException);
    await expectLater(
        draft(groups, [move(a, '新组'), cleanup]), throwsFormatException);
  });

  test('an error on the second move rolls back the first move, folder and feed',
      () async {
    final draft1 = await draft(groups, [move(a, '旅途'), ungroup(b)]);
    app.db.db.execute("""CREATE TRIGGER fail_second BEFORE INSERT ON books
      WHEN NEW.book_key = '$b' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END""");
    final seq = app.db.latestSeq;
    await expectLater(apply(draft1),
        throwsA(predicate((e) => e.toString().contains('synthetic failure'))));
    expect(folder(a), id('连载'));
    expect(folder(b), id('连载'));
    expect(
        app.db
            .listGroups()
            .where((g) => g.groupKey != 'group:root')
            .map((g) => g.name),
        ['连载']);
    expect(app.db.latestSeq, seq);
  });
  test(
      'tag dictionary, rename, color and complete sets, explicit merge preserves unrelated tags',
      () async {
    const merge = {
      'action': 'merge',
      'name': '山川',
      'newName': '地理',
      'color': '#6789ab'
    };
    await apply(await draft(tags, [
      set(a, ['山川', '地理']),
      set(b, ['山川', '待看']),
      set(c, ['地理'])
    ]));
    await expectLater(
        draft(tags, [
          {'action': 'edit', 'name': '山川', 'newName': '地理'}
        ]),
        throwsFormatException);
    final plan = await draft(tags, [
      set(a, ['地理', '留存']),
      set(c, []),
      merge,
      {'action': 'edit', 'name': '待看', 'newName': '读后', 'color': '#0099FF'},
      {'action': 'create', 'name': '留存', 'color': '6F88CC'},
    ]);
    expect(plan['after'], contains('全库合并标签'));
    expect(plan['after'], contains('目标标签改色为 #6789AB'));
    expect(plan['after'], contains('移除全部标签'));
    expect(plan['after'], contains('2 本'));
    expect(links(b), {tag('山川'), tag('待看')});
    await apply(plan);
    expect(links(a), {tag('地理'), tag('留存')});
    expect(links(b), {tag('地理'), tag('读后')});
    expect(links(c), isEmpty);
    final all = {for (final t in app.db.listTags()) t.name: t.colorValue};
    expect(all, {'地理': 0xff6789ab, '读后': 0xff0099ff, '留存': 0xff6f88cc});
  });
  test(
      'later association change blocks the entire tag merge and missing tags cannot bypass preview',
      () async {
    await apply(await draft(tags, [
      set(a, ['山川']),
      set(b, ['地理'])
    ]));
    final plan = await draft(tags, [
      {'action': 'merge', 'name': '山川', 'newName': '地理'},
      set(b, ['新建'])
    ]);
    await apply(await draft(tags, [
      set(c, ['山川'])
    ]));
    await expectLater(apply(plan), throwsFormatException);
    expect(links(a), {tag('山川')});
    expect(links(b), {tag('地理')});
    expect(links(c), {tag('山川')});
    expect(app.db.listTags(), hasLength(2));
    await expectLater(
        draft(tags, [
          set(a, ['地理']),
          set(a, ['山川'])
        ]),
        throwsFormatException);
    await expectLater(
        draft(tags, [
          {'action': 'merge', 'name': '山川', 'newName': '未知'}
        ]),
        throwsFormatException);
    await expectLater(
        draft(tags, [
          {'action': 'set', 'bookKey': a}
        ]),
        throwsFormatException);
  });
}
