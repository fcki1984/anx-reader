import 'dart:async';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

import '../../test/fixtures/embedding_bench/sample_book.dart';

void main() {
  test('repeat and overlap passage and note reads across explicit editions',
      () async {
    final dir = await Directory.systemTemp.createTemp('multi-book-lookup-');
    addTearDown(() => dir.delete(recursive: true));
    final app = AnxCloudApp(dataDir: dir.path);
    addTearDown(app.close);
    final selected = <Document>[];
    for (var i = 1; i <= 10; i++) {
      final file = File('${dir.path}/$i.epub');
      writeEpub(file.path, '<h1>同名章节</h1><p>渡口的第 $i 艘船正驶向远方。</p>');
      final blob = await app.blobStore.putBytes(await file.readAsBytes(),
          kind: 'book', originalFileName: '$i.epub');
      app.db.registerBlob(blob);
      final key = 'b$i';
      app.db.db.execute('''
        INSERT INTO books(book_key,title,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
        VALUES (?,?,?,?,'epub','2025-03-01','','2025-03-02','','',1)
      ''', [key, '同名书', blob.md5, blob.sha256]);
      selected.add({
        'bookKey': key,
        'fileSha256': blob.sha256,
        'passages': i != 2,
        'annotations': i != 1
      });
    }
    await app.fts.indexBookIfNeeded('b1');
    await app.fts.indexBookIfNeeded('b10');
    await app.db.writeTxn(() {
      final stamp = app.db.nextServerHlc(nodeId: 'fixture');
      app.db.upsertMergedNoteInTxn(
          SyncNoteRecord(
            noteKey: 'n2',
            bookKey: 'b2',
            cfi: 'epubcfi(/6/2!/4/2/1:1)',
            type: 'highlight',
            content: '第二本摘录',
            chapter: '同名章节',
            color: '66CCFF',
            styleHlc: stamp,
            readerNote: '第二本批注',
            readerNoteHlc: stamp,
            createTimeIso: '2025-01-01',
            updateTimeIso: '2025-01-01',
            isDeleted: false,
            deleteHlc: stamp,
          ),
          sourceDevice: 'fixture');
    });

    final tools = <String, ReaderTool>{};
    final citations = <Document>[];
    final started = Completer<void>(), release = Completer<void>();
    var delay = true;
    addOtherBookTools(tools,
        fts: app.fts,
        selected: selected,
        attached: 'attached',
        citations: citations,
        check: () {},
        abort: Completer<void>().future, select: (query, lookup, verify) async {
      final result = await lookup(query);
      if (delay) {
        delay = false;
        started.complete();
        await release.future;
      }
      return result;
    }, offset: 0);
    final passages = tools['search_book']!, notes = tools['search_notes']!;
    final schema = passages.schema['properties'];
    expect(schema['bookKey']['enum'], hasLength(9));
    expect(schema['query'], isNot(contains('maxLength')));
    await expectLater(passages.invoke({'query': '渡口', 'bookKey': 'b2'}),
        throwsFormatException);
    await expectLater(notes.invoke({'bookKey': 'b1'}), throwsFormatException);
    await expectLater(passages.invoke({'query': '渡口'}), throwsFormatException);
    await expectLater(
        passages.invoke({'query': '', 'bookKey': 'b1'}), throwsFormatException);
    expect(citations, isEmpty);

    // The only matching term is beyond the old relaxed FTS prefix.
    final longQuery =
        [for (var i = 0; i < 160; i++) 'unmatched$i', '渡口'].join(' ');
    final pending = passages.invoke({'query': longQuery, 'bookKey': 'b1'});
    await started.future;
    final next = await passages.invoke({'query': '渡口', 'bookKey': 'b10'});
    expect(next['passages'].single['index'], 1);
    expect(next['passages'].single['excerpt'], contains('第 10 艘'));
    for (var i = 0; i < 12; i++) {
      final page = await notes.invoke({'bookKey': 'b2'});
      expect(page['notes'].single['index'], 2);
    }
    release.complete();
    final first = await pending;
    expect(first['passages'].single['index'], 3);
    expect(first['passages'].single['excerpt'], contains('第 1 艘'));
    expect(citations.map((c) => c['bookKey']), ['b10', 'b2', 'b1']);

    for (var i = 0; i < 13; i++) {
      final key = i.isEven ? 'b1' : 'b10';
      final page = await passages.invoke({'bookKey': key, 'query': '渡口'});
      expect(page['passages'].single['bookKey'], key);
      expect(citations[page['passages'].single['index'] - 1],
          page['passages'].single);
    }
    expect(citations.map((c) => c['index']),
        [for (int i = 1; i <= citations.length; i++) i]);
    final before = citations.length;
    app.db.db
        .execute("UPDATE books SET file_sha256='changed' WHERE book_key='b1'");
    await expectLater(passages.invoke({'query': '渡口', 'bookKey': 'b1'}),
        throwsA(isA<ConversationConflict>()));
    expect(citations, hasLength(before));
    expect(first['passages'].single['index'], 3);
  });
}
