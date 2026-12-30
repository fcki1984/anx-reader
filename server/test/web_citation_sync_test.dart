import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/note_lookup.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/web_citation_limits.dart';
import 'package:test/test.dart';

import '../../test/fixtures/embedding_bench/sample_book.dart';

void main() {
  const title = '同名书';
  final a = 'md5:${'a' * 32}';
  Document conversation(List<Document> items) => ConversationCodec.native({
        'id': 'cross-book',
        'bookKey': a,
        'updatedAtMs': 100,
        'createdAtMs': 90,
        'messages': [
          {'role': 'user', 'content': '查证异书资料'},
          {
            'role': 'assistant',
            'content': '引用 [159] [160] [161] [162]',
            'citations': items
          }
        ]
      });

  test(
      'four real note pages, an overlapping page, then an excerpt from another edition survive native history and an old client edit',
      () async {
    final dir = await Directory.systemTemp.createTemp('anx-web-citations-');
    addTearDown(() => dir.delete(recursive: true));
    final app = AnxCloudApp(dataDir: dir.path);
    addTearDown(app.close);
    final file = File('${dir.path}/edition.epub');
    writeEpub(file.path,
        '<h1>原书章节</h1><p>${'岸边的树叶。' * 18}远处传来一阵汽笛声。${'风吹动水面。' * 16}</p>');
    final blob = await app.blobStore.putBytes(await file.readAsBytes(),
        kind: 'book', originalFileName: 'edition.epub');
    app.db.registerBlob(blob);
    final b = 'md5:${blob.md5}';
    app.db.db.execute('''
      INSERT INTO books(book_key,title,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?,?,?,?,'epub','2025-03-01','','2025-03-02','','',1)
    ''', [b, title, blob.md5, blob.sha256]);
    await app.db.writeTxn(() {
      for (var i = 1; i <= 161; i++) {
        final stamp = app.db.nextServerHlc(nodeId: 'test');
        app.db.upsertMergedNoteInTxn(
            SyncNoteRecord(
                noteKey: 'n$i',
                bookKey: b,
                cfi: 'epubcfi(/6/2!/4/2/1:$i)',
                type: 'highlight',
                content: '短句$i',
                chapter: '原书章节',
                color: '66CCFF',
                styleHlc: stamp,
                readerNote: '批注$i',
                readerNoteHlc: stamp,
                createTimeIso: '2025-01-01',
                updateTimeIso: '2025-01-01',
                isDeleted: false,
                deleteHlc: stamp),
            sourceDevice: 'test');
      }
    });
    final items = <Document>[];
    final notes = NoteLookup(app.db, app.db.getBook(b)!, items);
    for (final offset in [0, 50, 100, 150, 144]) {
      final result = await notes.tool.invoke({'offset': offset, 'limit': 50});
      expect(result['notes'].first['index'], offset + 1);
    }
    expect(items, hasLength(161));
    await app.fts.indexBookIfNeeded(b);
    final tools = <String, ReaderTool>{};
    addOtherBookTools(tools,
        fts: app.fts,
        selected: [
          {
            'bookKey': b,
            'fileSha256': blob.sha256,
            'passages': true,
            'annotations': false
          }
        ],
        attached: a,
        citations: items,
        check: () {},
        abort: Completer<void>().future,
        offset: 0);
    final result =
        await tools['search_book']!.invoke({'bookKey': b, 'query': '汽笛声'});
    expect(result['passages'].single['index'], 162);
    expect(items.last['excerpt'], contains('汽笛声'));
    expect(items.last['excerpt'], startsWith('…'));
    expect(items.last['excerpt'], endsWith('…'));
    final db = app.db;
    Future<void> put(Document row) => db.writeTxn(() {
          db.putAiHistoryBundleInTxn(bundle: {
            'baseRevision': db.historyRevision,
            'conversations': [row]
          }, sourceDevice: 'test');
        });
    await put(conversation(items));
    Document read() => db.getAiHistoryBundle()['conversations'].single;
    List refs(Document row) => row['evidence']['1']['citations'];
    final original = read();
    final converted = refs(original);
    expect(converted, hasLength(162));
    for (final n in [159, 160, 161, 162]) {
      expect(converted[n - 1]['number'], n);
      expect(converted[n - 1]['source']['fingerprint'], blob.md5);
      expect(converted[n - 1]['snapshot'], items[n - 1]['excerpt']);
    }
    // A previous client sent back only the 160 rows it knew how to read.
    converted.removeRange(160, 162);
    await put(
        {...original, 'updatedAt': 101, 'customTitle': 'changed on old phone'});
    final restored = read();
    expect(refs(restored), hasLength(162));
    expect(refs(restored).last['snapshot'], items.last['excerpt']);
    expect(
        db.getAiHistoryBundle(web: true)['conversations'].single['messages'][1]
            ['citations'],
        items);
    final out = Platform.environment['ANX_CITATION_FIXTURE'];
    if (out != null) {
      await file.copy('$out/edition.epub');
      await File('$out/answer.json').writeAsString(jsonEncode(restored));
    }
  });

  test(
      'import keeps valid numbers through the Web maximum and never expands the original excerpt budget',
      () {
    Document item(int n, {String text = 'row'}) =>
        {'index': n, 'bookKey': a, 'bookTitle': title, 'excerpt': text};
    List refs(List<Document> rows) =>
        ConversationCodec.forClient(conversation(rows))['evidence']['1']
            ['citations'];
    final all = refs([
      for (var n = 1; n <= WebCitationLimits.count + 1; n++) item(n),
      item(161),
      item(0)
    ]);
    expect(all.length, 606);
    expect(all.last['number'], 606);
    expect(
        refs([
          item(159),
          {...item(160), 'bookKey': 'wrong'},
          item(161, text: 'a' * 8193),
          item(162)
        ]).map((c) => c['number']),
        [159, 162]);
    expect(refs([for (var n = 1; n <= 161; n++) item(n, text: 'x' * 8192)]),
        hasLength(160));
    final native = {
      'scope': 'whole',
      'citations': [
        {'number': 1, 'locator': 'epubcfi(verified)'}
      ]
    };
    final row = ConversationCodec.forClient({
      ...conversation([item(1)]),
      'evidence': {'1': native}
    });
    expect(row['evidence']['1'], native);
  });
}
