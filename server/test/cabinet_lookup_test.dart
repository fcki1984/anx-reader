import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:test/test.dart';

void main() {
  const lookup = 'bookshelf_lookup';
  late Directory dir;
  late AnxCloudApp app;
  late ReaderTool tool;

  Map<String, ReaderTool> tools(Set<String> grants, {String? attached}) {
    final result = <String, ReaderTool>{};
    addLibraryTools(result, fts: app.fts, grants: grants, bookKey: attached);
    return result;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cabinet-lookup-');
    app = AnxCloudApp(dataDir: dir.path);
    app.db.db.execute('''
      INSERT INTO groups(group_key,name,parent_key,shelf,hlc,server_seq)
        VALUES ('folder','普通文件夹','group:root','book','',1),
               ('empty','漫画空夹','group:root','comic','',1);
      INSERT INTO books(book_key,title,author,format,group_key,create_time_iso,
        meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq,is_deleted)
        VALUES ('one','同名书','一作','epub','folder','2026','','2026-03','','',1,0),
               ('two','同名书','二作','pdf','group:root','2026','','2026-02','','',1,0),
               ('three','未分柜','三作','epub','folder','2026','','2026-01','','',1,0),
               ('four','同名书','画家','CBZ','group:root','2026','','2026-01','','',1,0),
               ('trash','回收站书籍','已删除','epub','folder','2026','','2026-04','','',1,1);
      INSERT INTO shelf_cabinets VALUES
        ('a','book','Study','study'),('b','comic','Study','study'),
        ('c','book','另一个','另一个'),('d','book','空柜%','空柜%'),
        ('e','book','新建空柜','新建空柜');
      INSERT INTO shelf_series VALUES
        ('series','a','柜内文件夹','柜内文件夹'),('empty','a','空文件夹','空文件夹'),
        ('same','c','柜内文件夹','柜内文件夹'),('removed','d','暂时为空','暂时为空');
      INSERT INTO shelf_places VALUES
        ('a','one','series',1),('a','two',NULL,NULL),('c','one',NULL,NULL),
        ('b','four',NULL,NULL),('d','trash','removed',NULL),('d','missing','removed',NULL),
        ('b','three',NULL,NULL),('a','four','series',NULL),('c','two','same',NULL);
    ''');
    tool = tools({lookup})[lookup]!;
  });

  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  test('cabinet lists include empty cabinets and page same names by shelf',
      () async {
    final first =
        await tool.invoke({'cabinetsOnly': true, 'query': 'tUD', 'limit': 1});
    expect(first['totalEntries'], 2);
    expect(first['hasMore'], isTrue);
    expect(first['cabinets'].single, {
      'cabinetId': 'a',
      'name': 'Study',
      'shelf': 'book',
      'bookCount': 2,
      'folders': [
        {'seriesId': 'series', 'name': '柜内文件夹', 'bookCount': 1},
        {'seriesId': 'empty', 'name': '空文件夹', 'bookCount': 0},
      ]
    });
    final second = await tool.invoke(
        {'cabinetsOnly': true, 'query': 'tUD', 'offset': first['nextOffset']});
    expect(second['cabinets'].single, {
      'cabinetId': 'b',
      'name': 'Study',
      'shelf': 'comic',
      'bookCount': 1,
      'folders': []
    });
    final empty = await tool.invoke({'cabinetsOnly': true, 'query': '%'});
    expect(empty['cabinets'].single, {
      'cabinetId': 'd',
      'name': '空柜%',
      'shelf': 'book',
      'bookCount': 0,
      'folders': [
        {'seriesId': 'removed', 'name': '暂时为空', 'bookCount': 0}
      ]
    });
    expect((await tool.invoke({'cabinetId': 'd'}))['results'], isEmpty);
    expect((await tool.invoke({'bookKey': 'trash'}))['results'], isEmpty);
    final all = await tool.invoke({'cabinetsOnly': true});
    expect(all['totalEntries'], 5);
    expect(all['cabinets'].singleWhere((c) => c['cabinetId'] == 'e'), {
      'cabinetId': 'e',
      'name': '新建空柜',
      'shelf': 'book',
      'bookCount': 0,
      'folders': []
    });
    expect(jsonEncode(all), isNot(contains('同名书')));
    expect(jsonEncode(all), isNot(contains('回收站书籍')));
    app.db.db.execute("UPDATE books SET is_deleted=0 WHERE book_key='trash'");
    final restored = await tool.invoke({'cabinetId': 'd'});
    expect(restored['results'].single['bookKey'], 'trash');
    final after = await tool.invoke({'cabinetsOnly': true, 'query': '%'});
    expect(after['cabinets'].single['bookCount'], 1);
    expect(after['cabinets'].single['folders'].single['bookCount'], 1);
  });

  test(
      'cabinet folders use their exact parent and keep ordinary folders separate',
      () async {
    expect(tool.schema['properties'], contains('seriesId'));
    expect(tool.description, isNot(contains('合集')));
    final cabinets = await tool.invoke({'cabinetsOnly': true, 'shelf': 'book'});
    final same = cabinets['cabinets'].singleWhere((c) => c['cabinetId'] == 'c');
    expect(same['folders'].single,
        {'seriesId': 'same', 'name': '柜内文件夹', 'bookCount': 1});
    for (final (cabinet, folder, keys) in [
      ('a', 'series', ['one']),
      ('a', 'empty', <String>[]),
      ('c', 'same', ['two']),
      ('d', 'removed', <String>[]),
    ]) {
      final result =
          await tool.invoke({'cabinetId': cabinet, 'seriesId': folder});
      expect(result['results'].map((book) => book['bookKey']), keys);
      expect(result['totalEntries'], keys.length);
    }
    final ordinary = await tool.invoke({'foldersOnly': true, 'shelf': 'book'});
    expect(ordinary['folders'].single['name'], '普通文件夹');
    final intersection = await tool.invoke(
        {'cabinetId': 'a', 'seriesId': 'series', 'groupKey': 'group:root'});
    expect(intersection['results'], isEmpty);
    app.db.db.execute("DELETE FROM shelf_series WHERE id='empty'");
    await expectLater(tool.invoke({'cabinetId': 'a', 'seriesId': 'empty'}),
        throwsA(isA<ToolInputError>()));
  });

  test('comic folders count and return only books on their own shelf',
      () async {
    app.db.db.execute('''
      INSERT INTO shelf_series VALUES ('comic-folder','b','柜内文件夹','柜内文件夹');
      UPDATE shelf_places SET series_id='comic-folder' WHERE cabinet_id='b';
    ''');
    final read = tools({lookup}, attached: 'four')[lookup]!;
    final result = await read.invoke({'cabinetsOnly': true, 'query': 'Study'});
    final cabinet = result['cabinets'].single;
    final folder = cabinet['folders'].single;
    expect(
        folder, {'seriesId': 'comic-folder', 'name': '柜内文件夹', 'bookCount': 1});
    final filters = {
      'cabinetId': cabinet['cabinetId'],
      'seriesId': folder['seriesId'],
    };
    final books = await read.invoke(filters);
    expect(books['results'].single['bookKey'], 'four');
    final end = await read.invoke({...filters, 'offset': 1});
    expect(end['results'], isEmpty);
    expect(end['totalEntries'], 1);
  });

  test('attachment and format select directory shelves for both kinds',
      () async {
    final attached = tools({lookup}, attached: 'one')[lookup]!;
    for (final (flag, list) in [
      ('foldersOnly', 'folders'),
      ('cabinetsOnly', 'cabinets')
    ]) {
      final comics = await tool.invoke({flag: true, 'format': 'cbz'});
      expect(comics[list].single['shelf'], 'comic');
      final books = await attached.invoke({flag: true, 'format': 'cbz'});
      expect(books[list], isNotEmpty);
      expect(books[list].map((row) => row['shelf']), everyElement('book'));
      await expectLater(attached.invoke({flag: true, 'shelf': 'comic'}),
          throwsA(isA<ToolInputError>()));
      for (final stale in ['missing', 'trash']) {
        await expectLater(
            tools({lookup}, attached: stale)[lookup]!.invoke({flag: true}),
            throwsA(isA<ToolInputError>()));
      }
    }
    final folders = await tool.invoke({'foldersOnly': true, 'shelf': 'book'});
    expect(folders['folders'].single['name'], '普通文件夹');
    final cabinets =
        await tool.invoke({'cabinetsOnly': true, 'shelf': 'comic'});
    expect(cabinets['cabinets'].single['cabinetId'], 'b');
  });

  test('page books once with ordinary folder and all cabinet memberships',
      () async {
    final first = await tool.invoke({'cabinetId': 'a', 'limit': 1});
    expect(first['totalEntries'], 2);
    expect(first['nextOffset'], 1);
    final book = first['results'].single;
    expect(book['bookKey'], 'one');
    expect(book['shelf'], 'book');
    expect(book['groupKey'], 'folder');
    expect(book['groupName'], '普通文件夹');
    expect(book['cabinets'], [
      {
        'cabinetId': 'a',
        'name': 'Study',
        'seriesId': 'series',
        'seriesName': '柜内文件夹'
      },
      {'cabinetId': 'c', 'name': '另一个'}
    ]);
    final second =
        await tool.invoke({'cabinetId': 'a', 'offset': first['nextOffset']});
    expect(second['results'].single['bookKey'], 'two');
    expect(second['results'].single['groupKey'], 'group:root');
    expect(second['hasMore'], isFalse);
    final end = await tool.invoke({'cabinetId': 'a', 'offset': 99});
    expect(end['totalEntries'], 2);
    expect(end['results'], isEmpty);
    final matching = await tool.invoke({
      'query': '二作',
      'cabinetId': 'a',
      'groupKey': 'group:root',
      'shelf': 'book',
      'format': 'pdf'
    });
    expect(matching['results'].single['bookKey'], 'two');
    expect((await tool.invoke({'bookKey': 'one', 'cabinetId': 'b'}))['results'],
        isEmpty);
  });

  test('ignore stray cross-shelf links and distinguish uncategorized books',
      () async {
    final comic = await tool.invoke({'shelf': 'comic', 'query': '同名书'});
    expect(comic['results'].single['bookKey'], 'four');
    expect(comic['results'].single['cabinets'], [
      {'cabinetId': 'b', 'name': 'Study'}
    ]);
    final empty = await tool.invoke({'withoutCabinet': true});
    expect(empty['results'].single['bookKey'], 'three');
    expect(empty['results'].single['groupName'], '普通文件夹');
    final exact = await tool.invoke({'bookKey': 'three'});
    expect(exact['results'].single['cabinets'], isEmpty);
    final none = await tool.invoke({'shelf': 'comic', 'withoutCabinet': true});
    expect(none['results'], isEmpty);
    app.db.db.execute('DELETE FROM shelf_cabinets');
    expect((await tool.invoke({'cabinetsOnly': true}))['cabinets'], isEmpty);
    expect((await tool.invoke({'withoutCabinet': true}))['totalEntries'], 4);
  });

  test('reject mixed modes and stale or ambiguous cabinet targets', () async {
    for (final args in [
      {'foldersOnly': true, 'cabinetsOnly': true},
      {'cabinetsOnly': true, 'groupKey': 'folder'},
      {'cabinetsOnly': true, 'withoutCabinet': true},
      {'foldersOnly': true, 'cabinetId': 'a'},
      {'foldersOnly': true, 'bookKey': 'one'},
      {'withoutCabinet': true, 'cabinetId': 'a'},
      {'cabinetId': 'Study'},
      {'cabinetId': 'a', 'shelf': 'comic'},
      {'cabinetId': 'a', 'seriesId': 'same'},
      {'cabinetId': 'c', 'seriesId': 'series'},
      {'cabinetId': 'b', 'seriesId': 'series'},
      {'cabinetId': 'a', 'seriesId': '柜内文件夹'},
      {'seriesId': 'series'},
      {'cabinetsOnly': true, 'seriesId': 'series'},
      {'withoutCabinet': true, 'seriesId': 'series'},
      {'shelf': 'mixed'},
      {'cabinetId': ''},
    ]) {
      await expectLater(tool.invoke(args), throwsFormatException,
          reason: args.toString());
    }
  });

  test('cabinet access needs the live lookup grant and performs no writes',
      () async {
    final grants = {'bookshelf_organize'};
    expect(tools(grants), isEmpty);
    grants.add(lookup);
    final read = tools(grants)[lookup]!;
    int changes() =>
        app.db.db.select('SELECT total_changes() AS n').single['n'];
    final before = changes();
    await read.invoke({'cabinetsOnly': true});
    await read.invoke({'cabinetId': 'a'});
    grants.remove(lookup);
    await expectLater(read.invoke({'cabinetsOnly': true}),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
    expect(changes(), before);
  });
}
