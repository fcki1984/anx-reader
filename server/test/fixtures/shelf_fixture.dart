import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;
import 'package:shelf/shelf_io.dart' as shelf_io;

final pixel = _landscape();

Uint8List _landscape() {
  final cover = img.Image(width: 240, height: 336);
  img.fill(cover, color: img.ColorRgb8(233, 221, 194));
  img.fillCircle(cover,
      x: 164, y: 102, radius: 36, color: img.ColorRgb8(191, 104, 72));
  for (var layer = 0; layer < 3; layer++) {
    final center = layer.isEven ? 73 : 180;
    final y = 125 + 55 * layer;
    final brightness = 48 * (2 - layer);
    img.fillPolygon(cover,
        vertices: [
          img.Point(-120, 336),
          img.Point(center, y),
          img.Point(370, 336)
        ],
        color:
            img.ColorRgb8(32 + brightness, 71 + brightness, 63 + brightness));
  }
  return img.encodePng(cover);
}

Uint8List comic(int index) {
  final archive = Archive();
  for (var i = 1; i <= 5; i++) {
    archive.addFile(ArchiveFile('$index-$i.png', pixel.length, pixel)
      ..lastModTime = 1700000000);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

String comicKey(int index) => 'md5:${md5.convert(comic(index))}';

Future<void> seedShelf(AnxCloudApp app, {int count = 14}) async {
  final db = app.db;
  final cover = await app.blobStore
      .putBytes(pixel, kind: 'cover', originalFileName: 'chosen.png');
  final group = SyncKeyBuilder.groupKey(id: 1, name: '连载');
  final stamp = db.nextServerHlc(nodeId: 'fixture');
  const time = '2026-02-01T00:00:00Z';
  await db.writeTxn(() {
    db.registerBlob(cover);
    db.upsertMergedGroupInTxn(
        SyncGroupRecord(
            groupKey: group,
            name: '连载',
            parentKey: 'group:root',
            isDeleted: false,
            hlc: stamp),
        sourceDevice: 'fixture');
    for (int i = 1; i <= count; i++) {
      final key = comicKey(i);
      db.upsertMergedBookInTxn(
          SyncBookRecord(
              bookKey: key,
              fileMd5: key.substring(4),
              title: '山居手记 · 第 $i 卷',
              author: '云帆',
              coverPath: 'cover/chosen.png',
              filePath: 'file/$i.cbz',
              rating: 4.5,
              groupKey: group,
              createTimeIso: time,
              metaHlc: stamp,
              lastReadPosition: 'cbz:1:3:5:0',
              readingPercentage: .6,
              progressUpdateTimeIso: time,
              progressHlc: stamp,
              isDeleted: false,
              deleteHlc: stamp),
          sourceDevice: 'fixture',
          coverSha256: cover.sha256,
          formatOverride: 'cbz');
    }
    final key = comicKey(1);
    const anchor = 'cbz:1:4:5:0';
    void note(String id, String type, String text,
        {ThoughtVersions? versions}) {
      final record = SyncNoteRecord(
          noteKey: id,
          bookKey: key,
          cfi: anchor,
          type: type,
          content: '雨后，溪上架起了木桥。',
          chapter: '山中来信',
          color: '66CCFF',
          styleHlc: stamp,
          readerNote: text,
          readerNoteHlc: stamp,
          createTimeIso: time,
          updateTimeIso: time,
          isDeleted: false,
          deleteHlc: stamp,
          referenceJson:
              id == 'ai' ? jsonEncode({'sessionId': 'sample'}) : null);
      db.upsertMergedNoteInTxn(
          versions == null ? record : record.withHistory(versions),
          sourceDevice: 'fixture');
    }

    final branches = ThoughtVersions.initial(stamp, '从溪水看时间').merge(
        ThoughtVersions.initial(
            HlcTimestamp(
                wallTimeMs: stamp.wallTimeMs + 1, counter: 0, nodeId: 'phone'),
            '从木桥看时间'));
    note('root', 'thought:v1:user:first', '水位为什么变了？');
    note('ai', 'thought:v1:ai:second:first', '从溪水看时间', versions: branches);
    note('child', 'thought:v1:user:third:second', '还可以看倒影。');
    note('mark', 'highlight', '');
    note('bookmark', 'bookmark', '');
  });
}

// A disposable loopback library for scripts and manual browser checks.
Future<void> main() async {
  final dir = await Directory.systemTemp.createTemp('anx-shelf-');
  final app = AnxCloudApp(dataDir: dir.path);
  try {
    await app.auth.setMasterPassword('SyntheticShelfOnly!');
    await seedShelf(app);
    final http = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
    stdout.writeln(jsonEncode({
      'port': http.port,
      'key': comicKey(1),
      'cbz': base64Encode(comic(1))
    }));
    await stdin.first;
    await http.close(force: true);
  } finally {
    await app.close();
    await dir.delete(recursive: true);
  }
}
