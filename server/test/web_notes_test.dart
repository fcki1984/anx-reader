import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  test(
      'two devices recolor a selection without overwriting its text, sources or thread',
      () async {
    final dir = await Directory.systemTemp.createTemp('note-colors-');
    final app = AnxCloudApp(dataDir: dir.path);
    final server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    final url = 'http://127.0.0.1:${server.port}/api';
    Future<Map<String, String>> device(String name) async {
      final token =
          await app.auth.issueDeviceToken(deviceName: name, platform: 'web');
      return {
        'authorization': 'Bearer ${token.token}',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json',
      };
    }

    final a = await device('A'), b = await device('B');
    final upload = await http.post(Uri.parse('$url/books/import'),
        headers: {...a, 'x-filename': 'sample.txt'},
        body: utf8.encode('Chapter 1\nFixture'));
    expect(upload.statusCode, 201);
    final book = jsonDecode(upload.body)['bookKey'];
    final list = Uri.parse('$url/books/${Uri.encodeComponent(book)}/notes');
    Future<dynamic> add(Map body, String id, [int status = 201]) async {
      final res = await http.post(list,
          headers: {...a, 'x-anx-operation': id}, body: jsonEncode(body));
      expect(res.statusCode, status, reason: res.body);
      return jsonDecode(utf8.decode(res.bodyBytes));
    }

    final mark = {
      'type': 'highlight',
      'cfi': 'cfi1',
      'content': 'source',
      'color': 'FF0000',
      'chapter': 'ch1',
      'readerNote': 'personal',
      'referenceJson': '{"v":1}'
    };
    final saved = await add(mark, 'mark-create-0001');
    final key = saved['noteKey'];
    final seq = saved['serverSeq'];
    await add(mark, 'mark-create-0001', 200);
    await add(mark, 'mark-create-0002', 200);
    await add({...mark, 'color': '00FF00'}, 'mark-create-0003', 409);
    expect(app.db.latestSeq, seq);
    final thought = {...mark, 'type': 'thought', 'readerNote': 'discussion'};
    const clientId = '9eaecd00bbaaccee0000000000000000';
    final root = await add({...thought, 'clientThoughtId': clientId},
        'abcdef00112233334444555566667777');
    expect(root['thoughtId'], clientId);
    final reply = await add({...thought, 'replyTo': root['thoughtId']},
        'abcdef00112233334444555566667778');
    expect(reply['thoughtId'], isNot(root['thoughtId']));
    expect(reply['replyTo'], root['thoughtId']);
    final notesBefore =
        app.db.listNotes().map((n) => n.record.toJson()).toList();
    Future<http.Response> color(
            Map<String, String> headers, String op, String value, int base) =>
        http.put(Uri.parse('$url/notes/$key'),
            headers: {
              ...headers,
              'x-anx-operation': op,
              'x-anx-base-seq': '$base'
            },
            body: jsonEncode({'bookKey': book, 'color': value}));
    expect(
        (await color(a, 'mark-recolor-0001', '00FF00', seq)).statusCode, 200);
    final version = app.db.latestSeq;
    expect(
        (await color(a, 'mark-recolor-0001', '00FF00', seq)).statusCode, 200);
    expect(
        (await color(b, 'mark-recolor-0002', '0000FF', seq)).statusCode, 409);
    expect(app.db.latestSeq, version);
    Future<void> check(Map<String, String> headers, String expected) async {
      final res = await http.get(list, headers: headers);
      expect(res.statusCode, 200);
      final rows = jsonDecode(utf8.decode(res.bodyBytes))['notes'] as List;
      expect(rows, hasLength(3));
      final row = rows.singleWhere((r) => r['noteKey'] == key);
      expect(row['color'], expected);
      for (final name in [
        'readerNote',
        'readerNoteHlc',
        'referenceJson',
        'referenceHlc',
        'createTimeIso',
        'chapter',
        'content',
        'cfi'
      ]) {
        expect(row[name], saved[name], reason: name);
      }
      for (final before in notesBefore.where((n) => n['noteKey'] != key)) {
        expect(app.db.getNote(before['noteKey'])!.record.toJson(), before);
      }
    }

    await check(b, '00FF00');
    expect((await color(b, 'mark-recolor-0003', '0000FF', version)).statusCode,
        200);
    await check(a, '0000FF');
    // Original regression: both readerNote values are null.
    final plain = {
      'type': 'highlight',
      'cfi': 'cfi2',
      'color': '00FF00',
      'content': 'quote'
    };
    final simple = await add(plain, 'plain-create-0001');
    await add(plain, 'plain-create-0002', 200);
    await add({...plain, 'color': 'FF2200'}, 'plain-create-0003', 409);
    expect(app.db.latestSeq, simple['serverSeq']);
  });
  test(
      'native import checks book, versions, duplicate floors and atomic deletion',
      () async {
    final dir = await Directory.systemTemp.createTemp('note-colors-');
    final app = AnxCloudApp(dataDir: dir.path);
    final server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    final url = 'http://127.0.0.1:${server.port}/api';
    Future<Map<String, String>> device(String name) async {
      final token =
          await app.auth.issueDeviceToken(deviceName: name, platform: 'web');
      return {
        'authorization': 'Bearer ${token.token}',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json',
      };
    }

    final a = await device('A'), b = await device('B');
    final upload = await http.post(Uri.parse('$url/books/import'),
        headers: {...a, 'x-filename': 'sample.txt'},
        body: utf8.encode('Chapter 1\nFixture'));
    expect(upload.statusCode, 201);
    final book = jsonDecode(upload.body)['bookKey'];
    final list = Uri.parse('$url/books/${Uri.encodeComponent(book)}/notes');
    final target = app.db.getBook(book)!.record;
    final snapshot = app.db.latestSeq;
    final fingerprint = {
      'fileMd5': target.fileMd5,
      'title': target.title,
      'author': target.author
    };
    const cfi = 'epubcfi(/6/2!/4/2,/1:1,/1:5)';
    final mark = {
      'type': 'highlight',
      'cfi': cfi,
      'content': '手记',
      'chapter': '起',
      'readerNote': '评论',
      'reference': {
        'v': 1,
        'bookKey': 'ref',
        'bookTitle': '参考',
        'author': '作者',
        'chapter': '章',
        'cfi': cfi,
        'content': '另一本'
      },
      'createTime': '2025-02-01T10:00:00Z',
      'updateTime': '2025-03-01T10:00:00Z',
      'color': '#0099cc'
    };
    final root = {...mark, 'type': 'thought:v1:user:first', 'readerNote': '根'};
    final reply = {
      ...mark,
      'type': 'thought:v1:ai:second:first',
      'readerNote': '回复'
    };
    final rows = [
      mark,
      {...mark, 'type': 'bookmark', 'color': '0.25'},
      root,
      reply,
      {...mark, 'cfi': 'broken'}
    ];
    Future<dynamic> save(List items,
        {Map? fp, int? base, bool accept = false, int status = 200}) async {
      final result = await http.post(Uri.parse('$list/import'),
          headers: a,
          body: jsonEncode({
            'version': 1,
            'book': fp ?? fingerprint,
            'notes': items,
            'latestSeq': base ?? snapshot,
            'acceptFuzzy': accept,
            'metaHlc': target.metaHlc.encode(),
          }));
      expect(result.statusCode, status, reason: result.body);
      return jsonDecode(utf8.decode(result.bodyBytes));
    }

    await save(rows, fp: {'title': 'other'}, accept: true, status: 400);
    final fuzzy = {...fingerprint, 'fileMd5': 'wrong'};
    await save(rows, fp: fuzzy, status: 400);
    await save([
      root,
      {...reply, 'type': 'unknown'}
    ], status: 400);
    expect(app.db.latestSeq, snapshot);
    final result = await save(rows);
    expect(result['added'], 4);
    expect(result['unlocated'], 1);
    final version = app.db.latestSeq;
    expect((await save(rows, fp: fuzzy, accept: true))['duplicates'], 4);
    expect(app.db.latestSeq, version);
    final changed = {...mark, 'color': 'ff9900', 'readerNote': ''};
    await save([changed], status: 409);
    expect((await save([changed], base: version))['updated'], 1);
    final saved = app.db
        .listNotes()
        .singleWhere((r) => r.record.type == 'highlight')
        .record;
    expect(saved.color, 'ff9900');
    expect(saved.readerNote, '评论');
    expect(saved.createTimeIso, '2025-02-01T10:00:00.000Z');
    expect(jsonDecode(saved.referenceJson!), mark['reference']);
    final selected =
        app.db.listNotes().where((r) => r.record.type != 'bookmark');
    final versions = {for (final n in selected) n.record.noteKey: n.serverSeq};
    final parent =
        selected.singleWhere((r) => r.record.thoughtId == 'first').record;
    final child =
        selected.singleWhere((r) => r.record.thoughtId == 'second').record;
    expect(child.replyTo, parent.thoughtId);
    expect(child.isAiThought, isTrue);
    Future<void> remove(Map expected, int status) async {
      final res = await http.post(Uri.parse('$url/notes/delete-selection'),
          headers: a, body: jsonEncode({'versions': expected}));
      expect(res.statusCode, status, reason: res.body);
    }

    final before = app.db.latestSeq;
    await remove({...versions, saved.noteKey: 0}, 409);
    expect(app.db.latestSeq, before);
    final extra = await http.post(list,
        headers: b,
        body: jsonEncode({...mark, 'type': 'thought', 'replyTo': 'second'}));
    expect(extra.statusCode, 201);
    await remove({...versions}..remove(child.noteKey), 200);
    expect(app.db.listNotes().length, 3);
    expect(app.db.getNote(child.noteKey)!.record.toJson(), child.toJson());
    final third = jsonDecode(utf8.decode(extra.bodyBytes));
    await remove({child.noteKey: versions[child.noteKey], third['noteKey']: third['serverSeq']}, 200);
    expect(app.db.listNotes().single.record.type, 'bookmark');
    expect(app.db.listNotes().single.record.color, '0.25');
    expect((await save([mark, root, reply]))['deleted'], 3);
    expect(app.db.listNotes().length, 1);
  });
}
