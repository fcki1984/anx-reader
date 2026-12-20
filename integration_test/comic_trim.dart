import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/service/comic/comic_session.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void registerComicTrimTests() {
  for (final pair in [false, true]) {
    testWidgets('CBZ rapid trim during decode, jump and reopen pair=$pair',
        (t) async {
      final prefs = Prefs().prefs;
      final oldLayout = prefs.getString('comicDefaultLayout');
      addTearDown(() async {
        if (oldLayout == null) {
          await prefs.remove('comicDefaultLayout');
        } else {
          await prefs.setString('comicDefaultLayout', oldLayout);
        }
      });
      final book = Book.mock().copyWith(
          id: -1, title: 'Scans $pair', filePath: 'file/trim-$pair.cbz');
      final archive = Archive();
      for (var n = 1; n <= 8; n++) {
        final image = img.Image(width: 240, height: 360);
        img.fill(image, color: img.ColorRgb8(255, 255, 255));
        img.fillRect(image,
            x1: 10 + n,
            y1: 16,
            x2: 229 - n,
            y2: 343,
            color: img.ColorRgb8(n * 20, 50, 80));
        img.drawString(image, '$n', font: img.arial48, x: 100, y: 145);
        archive.addFile(ArchiveFile.bytes('$n.png', img.encodePng(image)));
      }
      final original = ZipEncoder().encodeBytes(archive);
      final file = File(book.fileFullPath);
      await t.runAsync(() async {
        await prefs.setString('comicDefaultLayout', pair ? 'pair' : 'single');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(original);
        book.id = await bookDao.insertBook(book);
      });
      Future<void> wait(bool Function() check) async {
        for (var i = 0; i < 200; i++) {
          await t.pump(const Duration(milliseconds: 35));
          if (check()) return;
          await t
              .runAsync(() => Future.delayed(const Duration(milliseconds: 15)));
        }
        fail('CBZ image or position did not settle');
      }

      var page = 0;
      final raw = find.descendant(
          of: find.byType(ComicReadingPage), matching: find.byType(RawImage));
      Future<void> open(Book saved, ComicSession session) async {
        page = 0;
        await t.pumpWidget(MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: ComicReadingPage(
                book: saved,
                initialPage: session.initial.page,
                onProgress: (p, total, f) {
                  page = p;
                  session.onProgress(p, total, f);
                })));
        await wait(() => page == session.initial.page);
        await t.tapAt(t.getCenter(find.byType(ComicReadingPage)));
        await t.pump(const Duration(milliseconds: 420));
        await wait(() => find.byIcon(Icons.tune).evaluate().isNotEmpty);
      }

      final expected = pair ? [6, 7] : [6];
      Future<void> check() async {
        await wait(() => page == 6 && raw.evaluate().length == expected.length);
        expect(find.text(pair ? '6–7 / 8' : '6 / 8'), findsOneWidget);
        for (final (i, n) in expected.indexed) {
          final scan = t.widget<RawImage>(raw.at(i)).image!;
          final red = await t.runAsync(() async =>
              (await scan.toByteData())!.getUint8((40 * scan.width + 40) * 4));
          expect(red, n * 20);
          final crop = find
              .ancestor(of: raw.at(i), matching: find.byType(ClipRect))
              .first;
          expect(t.getSize(crop).width, closeTo(224 - 2 * n, .01));
          expect(t.getSize(crop).height, closeTo(332, .01));
        }
        expect(file.readAsBytesSync(), orderedEquals(original));
        expect(t.takeException(), isNull);
      }

      final queue = PdfPersistenceCoordinator();
      final session = ComicSession(book, persistence: queue);
      await open(book, session);
      final jump = t.widget<Slider>(find.byType(Slider)).onChangeEnd!;
      await t.tap(find.byIcon(Icons.tune));
      await t.pump();
      await t.pump(const Duration(milliseconds: 420));
      // Drive the two live callbacks without giving a pending decode time to finish.
      final setting = find.descendant(
          of: find.byType(ComicSettings),
          matching: find.byType(SwitchListTile));
      for (final (trim, position) in [
        (true, 4),
        (false, 2),
        (true, 8),
        (false, 3),
        (true, 6)
      ]) {
        t.widget<SwitchListTile>(setting).onChanged!(trim);
        await t.pump();
        jump(position.toDouble());
        await t.pump();
      }
      Navigator.of(t.element(find.byType(ComicSettings))).pop();
      await t.pump();
      await t.pump(const Duration(milliseconds: 450));
      await check();
      await t.pumpWidget(const SizedBox());
      // Finish queues I/O in the same zone as the session.
      Future<bool> finish(ComicSession session) async {
        final flush = session.finish();
        var flushed = false;
        flush.then((_) => flushed = true);
        await wait(() => flushed);
        return flush;
      }

      expect(await finish(session), isTrue);
      final stored = (await t.runAsync(() => bookDao.selectBookById(book.id)))!;
      final reopened = ComicSession(stored, persistence: queue);
      expect(reopened.initial.page, 6);
      await open(stored, reopened);
      await check();
      await t.pumpWidget(const SizedBox());
      // A quick reopen without turning a page may have nothing to write.
      await finish(reopened);
      final unchanged =
          (await t.runAsync(() => bookDao.selectBookById(book.id)))!;
      expect(unchanged.lastReadPosition, stored.lastReadPosition);
      expect(queue.pendingProgressForBook(book.id), isNull);
      debugPrint(
          'CBZ rapid trim: PASS pair=$pair, page 6, pixels, margins, archive and reopen');
    });
  }
}
