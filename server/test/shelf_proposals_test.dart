import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_cloud_server/services/shelf_cabinets.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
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

  Json create(String action, String name, [String? shelf]) =>
      {'action': action, 'name': name, if (shelf != null) 'shelf': shelf};
  Json add(String k, String name) =>
      {'action': 'addToCabinet', 'bookKey': k, 'name': name};
  Json cabinetFolder(String name, String folder, [String shelf = 'comic']) => {
        'action': 'createCabinetFolder',
        'name': name,
        'folderName': folder,
        'shelf': shelf
      };
  Json fileIn(String k, String cabinet, String folder) =>
      {...add(k, cabinet), 'folderName': folder};
  List<List> cabinetContents() => app.db.db.select('''
      SELECT c.shelf,c.name,s.name AS folder,p.book_key,p.sort_order
      FROM shelf_cabinets c JOIN shelf_series s ON s.cabinet_id=c.id
      LEFT JOIN shelf_places p ON p.cabinet_id=c.id AND p.series_id=s.id
      ORDER BY c.shelf,c.name,s.name,p.sort_order,p.book_key
      ''').map((r) => r.values.toList()).toList();
  List<String> cabinets(String shelf) => app.db.db
      .select('SELECT name FROM shelf_cabinets WHERE shelf=? ORDER BY name',
          [shelf])
      .map((r) => r['name'] as String)
      .toList();
  List<String> places(String k) => app.db.db
      .select('''
      SELECT c.name FROM shelf_places p JOIN shelf_cabinets c ON c.id=p.cabinet_id
      WHERE p.book_key=? ORDER BY c.name''', [k])
      .map((r) => r['name'] as String)
      .toList();

  test(
      'one preview combines ordinary folders, empty cabinets and multiple memberships',
      () async {
    final store = ShelfCabinets(app.db);
    final revision = store.revision;
    final changes = [
      add(a, 'A'),
      create('createCabinet', 'A', 'comic'),
      add(a, 'a'),
      move(a, '合卷'),
      create('createFolder', '合卷', 'comic'),
      create('createFolder', '待读'),
      create('createCabinet', 'A'),
      add(a, 'B'),
      add(b, 'B'),
    ];
    final plan = await draft(groups, changes);
    expect(plan['title'], contains('整理书架'));
    final lines = (plan['after'] as String).split('\n');
    expect(lines.where((s) => s.startsWith('新建文件夹')), hasLength(2));
    expect(lines.where((s) => s.startsWith('新建书柜')), hasLength(3));
    expect(lines.where((s) => s.startsWith('加入书柜')), hasLength(3));
    expect(plan['after'], contains('书籍架'));
    expect(plan['after'], contains('漫画架'));
    expect(plan['after'], contains('山居手记 · 第 1 卷'));
    expect(plan['after'], isNot(contains('md5:')));
    expect(cabinets('comic'), isEmpty);
    expect(store.revision, revision);
    await apply(plan);
    expect(store.revision, revision + 1);
    expect(cabinets('book'), ['A']);
    expect(cabinets('comic'), ['A', 'B']);
    expect(places(a), ['A', 'B']);
    expect(places(b), ['B']);
    expect(places(c), isEmpty);
    expect(folder(a), id('合卷'));
    expect(folder(b), id('连载'));
    expect(app.db.groupShelf(id('待读')), 'book');
    expect(app.db.groupShelf(id('合卷')), 'comic');
    await expectLater(apply(plan), throwsFormatException);
    final tools = <String, ReaderTool>{}, plans = <Json>[];
    addProposalTools(tools,
        db: app.db, sessionId: sessionId, grants: {groups}, proposals: plans);
    final before = writes();
    final repeated =
        await tools[groups]!.invoke({'atomic': true, 'changes': changes});
    expect(repeated['unchanged'], true);
    expect(plans, isEmpty);
    expect(writes(), before);
    expect(store.revision, revision + 1);
  });

  test('only ambiguous active editions need a short, consistent identifier',
      () async {
    const title = '同名"书\n第一卷';
    app.db.db.execute('UPDATE books SET title=?,author=?', [title, '']);
    app.db.db
        .execute('UPDATE books SET author=? WHERE book_key=?', ['另一作者', c]);
    final plan = await draft(
        groups, [move(a, 'A'), add(a, '柜"一'), add(b, '柜"一'), add(c, '柜"一')]);
    final text = plan['after'] as String;
    expect(text, contains(jsonEncode(title)));
    expect(text, contains(jsonEncode('柜"一')));
    expect(text, contains('另一作者'));
    expect(text, isNot(contains('""')));
    expect(text, isNot(contains('md5:')));
    final labels =
        RegExp(r'版本 [0-9a-f]{8}').allMatches(text).map((m) => m[0]).toList();
    expect(labels, hasLength(3));
    expect(labels[0], labels[1]);
    expect(labels[0], isNot(labels[2]));
    final tagsPlan = await draft(tags, [
      set(a, ['例']),
      set(b, ['例'])
    ]);
    expect(tagsPlan['after'], contains(labels[0]!));
    expect(tagsPlan['after'], contains(labels[2]!));
    expect(tagsPlan['after'], isNot(contains('md5:')));
    app.db.db.execute("UPDATE books SET format='pdf' WHERE book_key=?", [b]);
    final distinct = await draft(groups, [add(a, '新版'), add(b, '新版')]);
    expect(distinct['after'], isNot(contains('版本 ')));
    await expectLater(apply(plan), throwsFormatException);
  });

  test(
      'root destinations are explicit when migrated subfolders have the same names',
      () async {
    final nested =
        SyncKeyBuilder.groupKey(id: 1, name: '同名', parentKey: id('连载'));
    app.db.db.execute(
        """INSERT INTO groups(group_key,name,parent_key,shelf,hlc,server_seq)
        VALUES (?,'同名',?,'comic','',1)""", [nested, id('连载')]);
    final plan = await draft(groups, [
      create('createFolder', '同名', 'comic'),
      {...move(a, '同名'), 'shelf': 'comic'},
      {...ungroup(b), 'shelf': 'comic'}
    ]);
    expect('根目录下的文件夹'.allMatches(plan['after']), hasLength(2));
    await apply(plan);
    expect(folder(a), id('同名'));
    expect(folder(b), 'group:root');
    final rename = await draft(groups, [
      {'action': 'rename', 'name': '同名', 'newName': '另一名称'}
    ]);
    expect(rename['after'], contains('根目录下的文件夹'));
    final remove = await draft(groups, [
      ungroup(a),
      {'action': 'deleteEmpty', 'name': '同名'}
    ]);
    expect('根目录下的文件夹'.allMatches(remove['after']), hasLength(2));
    await apply(remove);
    expect(app.db.groupShelf(nested), 'comic');
    expect(app.db.groupShelf(id('同名')), isNull);
    for (final action in [move(a, '新建'), ungroup(c)]) {
      await expectLater(
          draft(groups, [
            {...action, 'shelf': 'book'}
          ]),
          throwsFormatException);
    }
  });

  test(
      'a large manual order is checked once and reordering invalidates the plan',
      () async {
    final keys = [
      for (var i = 0; i < 1000; i++)
        'md5:${i.toRadixString(16).padLeft(32, '0')}'
    ];
    app.db.db
        .execute("""INSERT INTO books(book_key,title,author,format,group_key,
        create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
        SELECT value,'第'||key||'卷','作者','cbz',?,'2026','','2026','','',1
        FROM json_each(?)""", [id('连载'), jsonEncode(keys)]);
    void order(Iterable<String> values) => app.db.db.execute(
        'UPDATE groups SET manual_order=? WHERE group_key=?',
        [jsonEncode(values.toList()), id('连载')]);
    order(keys);
    final plan = await draft(groups, [for (final k in keys) move(k, '批量')]);
    expect(plan['shelfVersion'], 2);
    expect(plan['after'].split('\n'), hasLength(keys.length + 1));
    order(keys.reversed);
    await expectLater(apply(plan), throwsFormatException);
    expect(folder(keys.last), id('连载'));
    order(keys);
    await apply(plan);
    expect(
        app.db.db.select('SELECT count(*) AS n FROM books WHERE group_key=?',
            [id('批量')]).single['n'],
        keys.length);
  });

  test(
      'a stored legacy folder signature and its original preview still confirm',
      () async {
    final plan = await draft(groups, [move(a, '旧方案'), move(b, '旧方案')]);
    final from = app.db.listGroups().singleWhere((g) => g.groupKey == id('连载'));
    final fields = {
      for (final k in [
        'tool',
        'id',
        'sessionId',
        'bookKey',
        'args',
        'cfi',
        'memoryId'
      ])
        k: plan[k]
    };
    final versions = <Object?>[];
    final lines = ['新建文件夹 "旧方案"'];
    for (final key in [a, b]) {
      final row = app.db.getBook(key)!;
      final book = row.record;
      versions.add([
        book.bookKey,
        book.metaHlc.encode(),
        book.deleteHlc.encode(),
        book.filePath,
        book.fileMd5,
        row.fileSha256,
        book.groupKey
      ]);
      versions.add([from.toJson(), null]);
      lines.add(
          '移动 "${book.title}" · "${book.author}" · CBZ · "$key" · "连载" → "旧方案"');
    }
    final legacy = {
      ...plan,
      'after': lines.join('\n'),
      'version': sha256
          .convert(utf8.encode(jsonEncode(
              [app.db.libraryId, app.db.generation, fields, versions])))
          .toString()
    }..remove('shelfVersion');
    await expectLater(
        apply({...legacy, 'after': plan['after']}), throwsFormatException);
    await expectLater(
        apply({...legacy, 'shelfVersion': 2}), throwsFormatException);
    await apply(legacy);
    expect(folder(a), id('旧方案'));
    expect(folder(b), id('旧方案'));
  });

  test(
      'create cabinets, empty folders and memberships in a single confirmation',
      () async {
    final revision = ShelfCabinets(app.db).revision;
    final changes = [
      create('createCabinet', 'A', 'comic'),
      cabinetFolder('A', 'Empty'),
      cabinetFolder('A', 'Art'),
      cabinetFolder('A', 'art'),
      add(a, 'A'),
      fileIn(a, 'A', 'Art'),
      fileIn(a, 'A', 'art'),
      fileIn(b, 'B', 'Art'),
      cabinetFolder('A', 'Art', 'book'),
    ];
    final plan = await draft(groups, changes);
    final lines = (plan['after'] as String).split('\n');
    expect(lines.where((s) => s.startsWith('新建书柜')), hasLength(3));
    expect(lines.where((s) => s.contains('新建文件夹')), hasLength(4));
    expect(lines.where((s) => s.startsWith('加入书柜')), hasLength(2));
    expect(cabinetContents(), isEmpty);
    await apply(plan);
    expect(cabinetContents(), [
      ['book', 'A', 'Art', null, null],
      ['comic', 'A', 'Art', a, null],
      ['comic', 'A', 'Empty', null, null],
      ['comic', 'B', 'Art', b, null],
    ]);
    expect(ShelfCabinets(app.db).revision, revision + 1);
    expect(folder(a), id('连载'));
    expect(app.db.getBook(a)!.noteCount, 5);
    final plans = <Json>[], tools = <String, ReaderTool>{};
    addProposalTools(tools,
        db: app.db, sessionId: sessionId, grants: {groups}, proposals: plans);
    final repeated =
        await tools[groups]!.invoke({'atomic': true, 'changes': changes});
    expect(repeated['unchanged'], true);
    expect(plans, isEmpty);
    expect(ShelfCabinets(app.db).revision, revision + 1);
  });

  test('file an existing cabinet member without disturbing any other position',
      () async {
    await apply(await draft(groups, [
      fileIn(a, 'A', 'Old'),
      fileIn(b, 'A', 'Old'),
      add(c, 'A'),
      fileIn(a, 'B', 'Keep')
    ]));
    app.db.db.execute(
        'UPDATE shelf_places SET sort_order=7 WHERE series_id IS NOT NULL');
    final before = cabinetContents();
    final plan = await draft(groups, [
      fileIn(a, 'A', 'New'),
      fileIn(b, 'A', 'Old'),
      fileIn(c, 'A', 'New'),
      add(a, 'B')
    ]);
    expect(plan['after'], contains('文件夹 "Old" → 文件夹 "New"'));
    expect(plan['after'], contains('柜内根目录 → 文件夹 "New"'));
    expect(cabinetContents(), before);
    await apply(plan);
    expect(
        cabinetContents(),
        unorderedEquals([
          ['comic', 'A', 'Old', b, 7],
          ['comic', 'A', 'New', a, null],
          ['comic', 'A', 'New', c, null],
          ['comic', 'B', 'Keep', a, 7],
        ]));
    expect(folder(a), id('连载'));
    expect(app.db.getBook(a)!.noteCount, 5);
    expect(app.db.getBook(a)!.record.readingPercentage, .6);
  });

  test('a replaced folder or changed source order invalidates the entire plan',
      () async {
    await apply(await draft(
        groups, [fileIn(a, 'A', 'Old'), cabinetFolder('A', 'New')]));
    final changes = [fileIn(a, 'A', 'New'), fileIn(b, 'B', 'New')];
    final first = await draft(groups, changes);
    app.db.db
        .execute("UPDATE shelf_series SET id='replacement' WHERE name='New'");
    await expectLater(apply(first), throwsFormatException);
    final second = await draft(groups, changes);
    app.db.db.execute('UPDATE shelf_places SET sort_order=1');
    await expectLater(apply(second), throwsFormatException);
    final third = await draft(groups, changes);
    app.db.db.execute(
        "UPDATE shelf_series SET name='Changed',name_key='changed' WHERE name='Old'");
    await expectLater(apply(third), throwsFormatException);
    expect(cabinets('comic'), ['A']);
    expect(places(b), isEmpty);
    expect(
        cabinetContents(), contains(equals(['comic', 'A', 'Changed', a, 1])));
  });

  test(
      'no ambiguous placements, wrong shelf or malformed cabinet folder changes',
      () async {
    for (final changes in <List<Json>>[
      [fileIn(a, 'A', 'one'), fileIn(a, 'a', 'two')],
      [fileIn(a, 'A', ' ')],
      [create('createCabinetFolder', 'A')],
      [
        {...cabinetFolder('A', 'target'), 'bookKey': a}
      ],
      [
        {...fileIn(a, 'A', 'target'), 'shelf': 'book'}
      ],
      [
        {...create('createCabinet', 'A'), 'folderName': 'not a cabinet'}
      ],
      [
        {...move(a, 'A'), 'folderName': 'not an ordinary folder'}
      ],
    ]) {
      await expectLater(draft(groups, changes), throwsFormatException);
    }
    expect(cabinetContents(), isEmpty);
    expect(cabinets('comic'), isEmpty);
  });

  test('adding again never moves a volume out of an ordered series', () async {
    await apply(await draft(groups, [add(a, 'A'), add(b, 'A')]));
    final db = app.db.db;
    db.execute("""INSERT INTO shelf_series (id,cabinet_id,name,name_key)
      SELECT 's',id,'正传','正传' FROM shelf_cabinets""");
    db.execute("""UPDATE shelf_places SET series_id='s',
        sort_order=CASE WHEN book_key=? THEN 1 ELSE 0 END""", [a]);
    List<List> order() => db
        .select(
            'SELECT book_key,series_id,sort_order FROM shelf_places WHERE series_id IS NOT NULL ORDER BY sort_order')
        .map((r) => r.values.toList())
        .toList();
    final expected = [
      [b, 's', 0],
      [a, 's', 1]
    ];
    expect(order(), expected);
    final tools = <String, ReaderTool>{}, plans = <Json>[];
    addProposalTools(tools,
        db: app.db, sessionId: sessionId, grants: {groups}, proposals: plans);
    final before = writes();
    for (final atomic in [false, true]) {
      final result = await tools[groups]!.invoke({
        'atomic': atomic,
        'changes': [add(a, 'A'), create('createCabinet', 'a', 'comic')]
      });
      expect(result['unchanged'], true);
      expect(result['requiresConfirmation'], false);
    }
    expect(plans, isEmpty);
    expect(writes(), before);
    final plan = await draft(groups, [add(a, 'A'), add(a, 'B'), add(c, 'A')]);
    expect(
        (plan['after'] as String)
            .split('\n')
            .where((s) => s.startsWith('加入书柜')),
        hasLength(2));
    await apply(plan);
    expect(order(), expected);
    expect(places(a), ['A', 'B']);
    expect(places(c), ['A']);
    expect(folder(a), id('连载'));
  });

  test(
      'stale cabinet identity, new placement or unavailable book blocks the whole batch',
      () async {
    await apply(await draft(groups, [create('createCabinet', 'A', 'comic')]));
    final plan = await draft(groups, [move(a, '合卷'), add(a, 'A')]);
    app.db.db.execute("DELETE FROM shelf_cabinets WHERE name='A'");
    await apply(await draft(groups, [create('createCabinet', 'A', 'comic')]));
    await expectLater(apply(plan), throwsFormatException);
    final next = await draft(groups, [move(a, '合卷'), add(a, 'A')]);
    await apply(await draft(groups, [add(a, 'A')]));
    await expectLater(apply(next), throwsFormatException);
    final lost = await draft(groups, [move(a, '合卷'), add(b, 'B')]);
    app.db.db.execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [b]);
    await expectLater(apply(lost), throwsFormatException);
    expect(folder(a), id('连载'));
    expect(cabinets('comic'), ['A']);
  });

  test(
      'rejects invalid names, opposite shelves, unrelated keys and unsupported cabinet changes',
      () async {
    for (final bad in <Json>[
      create('createFolder', '连载', 'book'),
      create('createFolder', 'x', 'mixed'),
      create('createCabinet', '未分柜'),
      create('createCabinet', '\n'),
      create('renameCabinet', 'A'),
      create('removeCabinet', 'A'),
      add(a, '全部'),
      add(a, 'first\nsecond'),
      add('missing', 'A'),
      {...add(a, 'A'), 'shelf': 'book'},
      {...add(a, 'A'), 'newName': 'B'},
      {...create('createCabinet', 'A'), 'bookKey': a},
      {'action': 'addToCabinet', 'name': 'A'}
    ]) {
      await expectLater(draft(groups, [bad]), throwsFormatException);
    }
    await expectLater(
        draft(groups, [create('createFolder', 'X'), move(a, 'X')]),
        throwsFormatException);
    expect(cabinets('comic'), isEmpty);
    expect(folder(a), id('连载'));
  });

  test('failed membership rolls back folder, cabinet, feed and revision',
      () async {
    final plan = await draft(groups, [move(a, '合卷'), add(a, 'A'), add(b, 'A')]);
    app.db.db
        .execute("""CREATE TRIGGER fail_member BEFORE INSERT ON shelf_places
      WHEN NEW.book_key = '$b' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END""");
    final seq = app.db.latestSeq, revision = ShelfCabinets(app.db).revision;
    await expectLater(apply(plan),
        throwsA(predicate((e) => e.toString().contains('synthetic failure'))));
    expect(cabinets('comic'), isEmpty);
    expect(places(a), isEmpty);
    expect(folder(a), id('连载'));
    expect(app.db.groupShelf(id('合卷')), isNull);
    expect(app.db.latestSeq, seq);
    expect(ShelfCabinets(app.db).revision, revision);
  });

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
