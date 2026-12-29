import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart' show Request;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late String key, notes;
  late Map<String, String> tokens;

  Future<Map> call(String method, String path,
      {String device = 'A',
      Map? data,
      int status = 200,
      Map<String, String>? headers,
      List<int>? raw}) async {
    final res = await app.buildHandler()(Request(
        method, Uri.parse('http://offline.invalid/api/$path'),
        headers: {
          'authorization': 'Bearer ${tokens[device]}',
          'x-anx-library': app.db.libraryId,
          'x-anx-generation': app.db.generation,
          'content-type': 'application/json',
          ...?headers,
        },
        body: raw ?? (data == null ? null : utf8.encode(jsonEncode(data)))));
    final text = await res.readAsString();
    expect(res.statusCode, status, reason: text);
    return jsonDecode(text) as Map;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-mark-');
    app = AnxCloudApp(dataDir: root.path);
    tokens = {
      for (final name in ['A', 'B'])
        name:
            (await app.auth.issueDeviceToken(deviceName: name, platform: 'web'))
                .token
    };
    final book = await call('POST', 'books/import',
        raw: utf8.encode('Chapter 1\nFixture'),
        headers: {'x-filename': 'sample.txt'},
        status: 201);
    key = book['bookKey'];
    notes = 'books/${Uri.encodeComponent(key)}/notes';
  });
  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });
  const cfi = 'epubcfi(/6/2!/4/2,/1:1,/1:5)';
  const mark = {
    'type': 'highlight',
    'readerNote': '附带手记',
    'cfi': cfi,
    'color': 'FF8800',
    'content': '选文',
    'chapter': '第一章',
    'referenceJson': '{"v":1,"caption":"出处"}'
  };
  Future<Map> add(Map data) => call('POST', notes, data: data, status: 201);
  Future<Map> remove(Map row,
          {int status = 200, String id = 'operation-mark-00001'}) =>
      call('POST', 'notes/${row['noteKey']}/remove-mark',
          status: status,
          headers: {
            'x-anx-base-seq': '${row['serverSeq']}',
            'x-anx-operation': id
          });
  Future<List> peer() async => (await call('GET', notes, device: 'B'))['notes'];
  Future<Map> import(List items,
      {bool preview = false,
      Map? restore,
      int status = 200,
      bool fuzzy = false}) {
    final book = app.db.getBook(key)!.record;
    return call('POST', preview ? '$notes/import-preview' : '$notes/import',
        status: status,
        data: {
          'book': {
            'fileMd5': fuzzy ? 'other' : book.fileMd5,
            'title': book.title,
            'author': book.author
          },
          'version': 1,
          'notes': items,
          'metaHlc': book.metaHlc.encode(),
          'latestSeq': app.db.latestSeq,
          'acceptFuzzy': fuzzy,
          if (restore != null) 'restoreMarks': restore,
        });
  }

  for (final type in ['highlight', 'underline']) {
    test(
        'remove $type preserves annotation text, source, two independent floors and operation id',
        () async {
      final original = await add({...mark, 'type': type});
      final parent =
          await add({...mark, 'type': 'thought', 'readerNote': '独立想法'});
      final child = await add({
        ...mark,
        'type': 'thought',
        'readerNote': '独立回复',
        'replyTo': parent['thoughtId']
      });
      final seq = app.db.latestSeq;
      await remove({...original, 'serverSeq': 0}, status: 409);
      await remove(parent, status: 409);
      await call('DELETE', 'notes/${original['noteKey']}',
          headers: {'x-anx-base-seq': '${original['serverSeq']}'}, status: 409);
      expect(app.db.latestSeq, seq);
      final result = await remove(original);
      final preserved = result['preserved'] as Map;
      expect(preserved['isThought'], true);
      expect(preserved['isAiThought'], false);
      expect(preserved['replyTo'], isNull);
      for (final field in [
        'readerNote',
        'referenceJson',
        'cfi',
        'content',
        'chapter',
        'color',
        'createTimeIso'
      ]) {
        expect(preserved[field], original[field], reason: field);
      }
      final after = await peer();
      expect(after, unorderedEquals([parent, child, preserved]));
      expect(app.db.getNote(original['noteKey'])!.record.isDeleted, true);
      final applied = app.db.latestSeq;
      await remove(original);
      expect(app.db.latestSeq, applied);
      expect(await peer(), unorderedEquals(after));
    });
  }
  test('empty mark can be removed without inventing a thought', () async {
    final original = await add({...mark, 'readerNote': ''});
    expect((await remove(original))['preserved'], isNull);
    expect(await peer(), isEmpty);
  });
  test('an updated mark cannot be detached from a stale selection', () async {
    final v1 = await add(mark);
    final v2 = await call('PUT', 'notes/${v1['noteKey']}',
        device: 'B',
        headers: {'x-anx-base-seq': '${v1['serverSeq']}'},
        data: {'bookKey': key, 'readerNote': '新手记'});
    await remove(v1, status: 409);
    expect(await peer(), [v2]);
  });
  test(
      'preview is read-only and restore is limited to selected, exact, deleted mark revisions',
      () async {
    final list = [
      mark,
      {
        ...mark,
        'type': 'underline',
        'cfi': 'epubcfi(/6/4)',
        'readerNote': '另一个手记'
      },
      {...mark, 'type': 'thought:v1:me:root', 'cfi': 'epubcfi(/6/6)'}
    ];
    for (final item in list) {
      final row = await add(item);
      await call('DELETE', 'notes/${row['noteKey']}',
          data: {'deleteHandwriting': true},
          headers: {'x-anx-base-seq': '${row['serverSeq']}'});
    }
    expect(await peer(), isEmpty);
    final snap = app.db.latestSeq;
    await import([
      {...mark, 'color': 'bad color'}
    ], preview: true, status: 400);
    expect(app.db.latestSeq, snap);
    final testPreview = await import([
      ...list,
      {...mark, 'cfi': 'broken'},
      {...mark, 'cfi': 'epubcfi(/6/10)'}
    ], preview: true);
    expect(testPreview['added'], 1);
    expect(testPreview['deleted'], 3);
    expect(testPreview['unlocated'], 1);
    expect(testPreview['recoverable'], hasLength(2));
    expect((await import(list, preview: true, fuzzy: true))['recoverable'],
        isEmpty);
    expect((await import(list))['deleted'], 3);
    expect(app.db.latestSeq, snap);
    final selected = testPreview['recoverable'][0];
    final restore = {selected['key']: selected['version']};
    await import(list, restore: restore, fuzzy: true, status: 409);
    await import(list, restore: {selected['key']: 0}, status: 409);
    expect(app.db.latestSeq, snap);
    final result = await import(list, restore: restore);
    expect(result['restored'], 1);
    expect(result['deleted'], 2);
    final one = (await peer()).single;
    expect(one['readerNote'], '附带手记');
    expect(one['type'], 'highlight');
    expect(one['noteKey'], selected['key']);
    expect(one['hasConflict'], false);
    final applied = app.db.latestSeq;
    await import([
      {...mark, 'cfi': 'epubcfi(/6/10)'},
      ...list
    ], restore: restore, status: 409);
    expect(app.db.latestSeq, applied);
    expect(await peer(), [one]);
  });
}
