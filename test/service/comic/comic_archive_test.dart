import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  late Directory root;
  late File comic;
  final image = img.Image(width: 20, height: 30)
    ..clear(img.ColorRgb8(50, 90, 150));
  final png = img.encodePng(image);
  final jpg = img.encodeJpg(image);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cbz-test');
    comic = File('${root.path}/本地 漫画.CBZ');
  });
  tearDown(() async => root.delete(recursive: true));

  Future<void> write(Map<String, List<int>> files) async {
    final archive = Archive();
    for (final entry in files.entries) {
      archive.addFile(ArchiveFile.bytes(entry.key, entry.value)
        ..compression = entry.key.endsWith('.jpg')
            ? CompressionType.none
            : CompressionType.deflate);
    }
    await comic.writeAsBytes(ZipEncoder().encode(archive));
  }

  test('natural mixed-case page order across subfolders excludes junk',
      () async {
    await write({
      '__MACOSX/Chapter2/3.png': png,
      'Thumbs.db': png,
      '.hidden/2.png': png,
      'chapter2/._2.png': png,
      '../1.png': png,
      'Chapter10/3.png': png,
      'chapter2/10.png': png,
      r'Chapter2\2.jpg': jpg,
      './chapter2/1.PNG': png,
      'ComicInfo.xml': png,
    });
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    expect(archive.names, [
      'chapter2/1.PNG',
      'Chapter2/2.jpg',
      'chapter2/10.png',
      'Chapter10/3.png'
    ]);
    expect(archive.length, 4);
    expect(() => archive.names.clear(), throwsUnsupportedError);
    final pages = await Future.wait([archive.page(1), archive.page(0)]);
    expect(pages, [jpg, png]);
    await expectLater(archive.page(-1), throwsRangeError);
    await expectLater(archive.page(4), throwsRangeError);
    await archive.close();
    await expectLater(archive.page(0), throwsStateError);
    expect(root.listSync(), hasLength(1));
  });

  test('allows ordinary colon names and rejects rooted or traversing paths',
      () async {
    await write({
      'Re:Zero/001.jpg': jpg,
      '/absolute/002.png': png,
      r'C:\drive\003.png': png,
      '../004.png': png,
      'folder/../../005.png': png,
      'safe/006.png': png,
    });
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    expect(archive.names, ['Re:Zero/001.jpg', 'safe/006.png']);
    expect(archive.length, 2);
    expect(await archive.page(0), jpg);
  });

  test('cover skips bad pages, preserves aspect and returns a small JPEG',
      () async {
    final large = img.Image(width: 900, height: 1800)
      ..clear(img.ColorRgb8(190, 25, 30));
    await write({
      '10.png': png,
      '2.jpg': img.encodeJpg(large),
      '1.png': [0, 1]
    });
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    expect(archive.length, 3);
    await expectLater(archive.page(0), throwsFormatException);
    expect(await archive.page(2), png);
    final bytes = await ComicArchive.cover(comic.path);
    final cover = img.decodeJpg(bytes)!;
    expect((cover.width, cover.height), (400, 800));
    expect(cover.getPixel(10, 10).r, greaterThan(150));
  });

  test('payload is read on demand, CRC failure leaves later pages readable',
      () async {
    await write({'1.jpg': jpg, '2.png': png});
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    // Change only a payload after opening, leaving both headers intact.
    final data = await comic.readAsBytes();
    final offset = ByteData.sublistView(data);
    final start = 30 +
        offset.getUint16(26, Endian.little) +
        offset.getUint16(28, Endian.little);
    data[start + 10] ^= 1;
    await comic.writeAsBytes(data);
    await expectLater(archive.page(0), throwsFormatException);
    expect(await archive.page(1), png);
    expect(img.decodeJpg(await ComicArchive.cover(comic.path))!.height, 30);
  });

  test('oversized page declaration is rejected without inflating', () async {
    await write({'1.png': png, '2.jpg': jpg});
    final data = await comic.readAsBytes();
    final zip = ByteData.sublistView(data);
    final offset = zip.getUint32(data.length - 6, Endian.little);
    zip.setUint32(offset + 24, 1 << 30, Endian.little);
    await comic.writeAsBytes(data);
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    await expectLater(archive.page(0), throwsFormatException);
    expect(await archive.page(1), jpg);
  });

  test('WebP, GIF and BMP have readable pages and JPEG covers', () async {
    for (final entry in {
      'image.WebP': img.encodeWebP(image),
      'image.GIF': img.encodeGif(image),
      'image.bmp': img.encodeBmp(image),
    }.entries) {
      await write({entry.key: entry.value});
      final archive = await ComicArchive.open(comic.path);
      expect(await archive.page(0), entry.value);
      await archive.close();
      final cover = img.decodeJpg(await ComicArchive.cover(comic.path))!;
      expect((cover.width, cover.height), (20, 30));
    }
  });

  test('huge raster dimensions are rejected before rendering', () async {
    final huge = Uint8List.fromList(png);
    final data = ByteData.sublistView(huge);
    data.setUint32(16, 30000);
    data.setUint32(20, 30000);
    data.setUint32(29, getCrc32(Uint8List.sublistView(huge, 12, 29)));
    await write({'1.png': huge, '2.png': png});
    final archive = await ComicArchive.open(comic.path);
    addTearDown(archive.close);
    await expectLater(archive.page(0), throwsFormatException);
    expect(await archive.page(1), png);
    expect(img.decodeJpg(await ComicArchive.cover(comic.path))!.height, 30);
  });

  test('non-zip, empty directory, all corrupt images are not importable',
      () async {
    await comic.writeAsString('not a zip');
    await expectLater(ComicArchive.open(comic.path), throwsFormatException);
    await write({
      'file.txt': [0]
    });
    await expectLater(ComicArchive.open(comic.path), throwsFormatException);
    await write({
      '1.png': [137, 0],
      '2.jpg': [255, 216, 0]
    });
    await expectLater(ComicArchive.cover(comic.path), throwsFormatException);
  });
}
