import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/comic/comic_import.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/comic/comic_session.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Run after the book fixtures so the comic cannot affect their library counts.
void registerComicSmoke() {
  testWidgets(
      'CBZ import, natural order, native reader and progress restoration',
      (tester) async {
    final folder = await Directory.systemTemp.createTemp('reader_comic_');
    addTearDown(() => folder.delete(recursive: true));
    final staged = File('${folder.path}/Sea.CBZ');
    final archive = Archive();
    for (final n in [10, 1, 2]) {
      final picture = img.Image(width: 160, height: 240)
        ..clear(img.ColorRgb8(20 * n, 70, 50));
      archive.addFile(ArchiveFile.bytes('book/$n.PNG', img.encodePng(picture)));
    }
    await staged.writeAsBytes(ZipEncoder().encodeBytes(archive));
    final digest = await MD5Service.calculateFileMd5(staged.path);
    final book = await importComic(staged, digest!);
    expect(book.isComic, isTrue);
    expect(File(book.coverFullPath).lengthSync(), greaterThan(0));
    final cbz = await ComicArchive.open(book.fileFullPath);
    expect(cbz.names, ['book/1.PNG', 'book/2.PNG', 'book/10.PNG']);
    await cbz.close();
    final prefs = Prefs().prefs;
    final oldWidth = prefs.getInt('comicDefaultWidth');
    addTearDown(() async {
      if (oldWidth == null) {
        await prefs.remove('comicDefaultWidth');
      } else {
        await prefs.setInt('comicDefaultWidth', oldWidth);
      }
    });
    await prefs.setInt('comicDefaultWidth', 80);
    final session = ComicSession(book);
    var current = 0;
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: ComicReadingPage(
            book: book,
            onProgress: (page, count, offset) {
              current = page;
              session.onProgress(page, count, offset);
            })));
    Future<void> waitPage(int target) async {
      for (var i = 0; i < 120 && current != target; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(current, target);
    }

    await waitPage(1);
    final rect = tester.getRect(find.byType(ComicReadingPage));
    final image = find.descendant(
        of: find.byType(ComicReadingPage), matching: find.byType(RawImage));
    expect(tester.widget<RawImage>(image.first).width, closeTo(rect.width * .8, 1));
    debugPrint('CBZ: PASS comic default width');
    await tester.tapAt(Offset(rect.left + rect.width * .87, rect.center.dy));
    await waitPage(2);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(await session.finish(), isTrue);
    final saved = await bookDao.selectBookById(book.id);
    final progress = ComicProgress.parse(saved.lastReadPosition);
    expect(progress.page, 2);
    expect(progress.total, 3);
    debugPrint(
        'CBZ: PASS import, natural sorting, native page turn and saved position');
  });
}
