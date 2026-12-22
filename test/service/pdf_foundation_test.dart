import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_keyboard_handler.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_progress_guard.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_navigation.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_tts_adapter.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/pdf/pdf_background_search_service.dart';
import 'package:anx_reader/service/pdf/pdf_import_service.dart';
import 'package:anx_reader/service/pdf/pdf_margin_cropper.dart';
import 'package:anx_reader/service/pdf/pdf_metadata_parser.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:langchain_core/chat_models.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Builds a minimal valid PDF byte payload containing a trailer `/Info`
/// dictionary AND an Outline item whose `/Title` appears later in the file.
Uint8List _buildPdfWithInfoAndOutline({
  required String docTitle,
  required String docAuthor,
  required String outlineTitle,
}) {
  final buf = StringBuffer();
  final offsets = <int>[];

  void addObj(int num, String body) {
    offsets.add(buf.length);
    buf.write('$num 0 obj\n$body\nendobj\n');
  }

  buf.write('%PDF-1.4\n');
  addObj(1, '<< /Type /Catalog /Pages 3 0 R /Outlines 4 0 R >>');
  addObj(2, '<< /Title ($docTitle) /Author ($docAuthor) >>');
  addObj(3, '<< /Type /Pages /Kids [] /Count 0 >>');
  addObj(4, '<< /Type /Outlines /First 5 0 R /Last 5 0 R /Count 1 >>');
  addObj(5, '<< /Title ($outlineTitle) /Parent 4 0 R >>');

  final xrefOffset = buf.length;
  buf.write('xref\n0 ${offsets.length + 1}\n');
  buf.write('0000000000 65535 f \n');
  for (final off in offsets) {
    buf.write('${off.toString().padLeft(10, '0')} 00000 n \n');
  }
  buf.write(
    'trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R /Info 2 0 R >>\n'
    'startxref\n$xrefOffset\n%%EOF\n',
  );
  return Uint8List.fromList(latin1.encode(buf.toString()));
}

void main() {
  group('PdfLocator legacy epubcfi round-trip', () {
    test('encodes 1-based pages to exact foliate-js fake.fromIndex format', () {
      expect(PdfLocator.encodePageCfi(1), 'epubcfi(/6/2)');
      expect(PdfLocator.encodePageCfi(2), 'epubcfi(/6/4)');
      expect(PdfLocator.encodePageCfi(12), 'epubcfi(/6/24)');
      expect(PdfLocator.encodePageCfi(300), 'epubcfi(/6/600)');
    });

    test('decodes valid even-step page CFIs and optional legacy bang suffix',
        () {
      expect(PdfLocator.decodePageCfi('epubcfi(/6/2)'), 1);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/4)'), 2);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/24)'), 12);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/600)'), 300);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/24!)'), 12);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/24!/4/2)'), 12);
    });

    test('clamps page when maxPage is specified', () {
      expect(PdfLocator.decodePageCfi('epubcfi(/6/600)', maxPage: 50), 50);
    });

    test('rejects invalid or odd-step CFIs', () {
      expect(PdfLocator.decodePageCfi(''), isNull);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/0)'), isNull);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/1)'), isNull);
      expect(PdfLocator.decodePageCfi('epubcfi(/6/3)'), isNull);
      expect(PdfLocator.decodePageCfi('invalid'), isNull);
    });
  });

  group('PdfLocator dest and selection anchors', () {
    test('encodes and decodes dest hrefs', () {
      final href = PdfLocator.encodeDestHref(15, normalizedY: 0.25);
      expect(href, 'pdf-dest:p=15&y=0.2500');
      final decoded = PdfLocator.decodeDestHref(href);
      expect(decoded, const PdfDestLocation(pageNumber: 15, normalizedY: 0.25));
      expect(PdfLocator.extractPageNumber(href), 15);
    });

    test('encodes and decodes single-page and cross-page selection anchors',
        () {
      final single = PdfLocator.encodeSelectionAnchor(
        startPage: 4,
        startOffset: 10,
        endOffset: 42,
      );
      expect(single, 'pdf-sel:v1:p=4&s=10&e=42');
      expect(
        PdfLocator.decodeSelectionAnchor(single),
        const PdfSelectionAnchor(
          startPage: 4,
          startOffset: 10,
          endPage: 4,
          endOffset: 42,
        ),
      );

      final cross = PdfLocator.encodeSelectionAnchor(
        startPage: 10,
        startOffset: 300,
        endPage: 11,
        endOffset: 25,
      );
      expect(cross, 'pdf-sel:v1:p=10&s=300&ep=11&e=25');
      final decodedCross = PdfLocator.decodeSelectionAnchor(cross)!;
      expect(decodedCross.isSinglePage, isFalse);
      expect(decodedCross.containsPage(10), isTrue);
      expect(decodedCross.containsPage(11), isTrue);
      expect(decodedCross.containsPage(12), isFalse);
    });

    test('normalizes reversed cross-page endpoints', () {
      final normalized = PdfLocator.encodeSelectionAnchor(
        startPage: 8,
        startOffset: 12,
        endPage: 7,
        endOffset: 90,
      );
      expect(normalized, 'pdf-sel:v1:p=7&s=90&ep=8&e=12');
    });

    test('sorts PDF locations strictly in numeric page & offset order', () {
      final locs = [
        PdfLocator.encodeSelectionAnchor(
          startPage: 10,
          startOffset: 5,
          endOffset: 20,
        ),
        PdfLocator.encodeSelectionAnchor(
          startPage: 2,
          startOffset: 100,
          endOffset: 150,
        ),
        PdfLocator.encodeSelectionAnchor(
          startPage: 2,
          startOffset: 9,
          endOffset: 30,
        ),
        PdfLocator.encodePageCfi(1),
      ];
      locs.sort((a, b) => PdfLocator.compareReadingOrder(a, b) ?? 0);
      expect(locs, [
        'epubcfi(/6/2)',
        'pdf-sel:v1:p=2&s=9&e=30',
        'pdf-sel:v1:p=2&s=100&e=150',
        'pdf-sel:v1:p=10&s=5&e=20',
      ]);
    });
  });

  group('PdfMetadataParser ownership verification', () {
    test('extracts UTF-8 XMP title and multiple creators', () {
      const xmp = '''
%PDF-1.7
<x:xmpmeta>
  <rdf:RDF>
    <rdf:Description>
      <dc:title><rdf:Alt><rdf:li xml:lang="x-default">深入理解计算机系统 &amp; 实践</rdf:li></rdf:Alt></dc:title>
      <dc:creator><rdf:Seq><rdf:li>Randal Bryant</rdf:li><rdf:li>David O&apos;Hallaron</rdf:li></rdf:Seq></dc:creator>
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>
''';
      final meta =
          PdfMetadataParser.parseBytes(Uint8List.fromList(utf8.encode(xmp)));
      expect(meta.title, '深入理解计算机系统 & 实践');
      expect(meta.author, "Randal Bryant, David O'Hallaron");
    });

    test(
        'regression: returns trailer /Info title instead of later Outline /Title',
        () {
      final pdfBytes = _buildPdfWithInfoAndOutline(
        docTitle: 'Actual document title',
        docAuthor: 'Document Author',
        outlineTitle: 'Chapter one',
      );
      final meta = PdfMetadataParser.parseBytes(pdfBytes);
      expect(meta.title, 'Actual document title');
      expect(meta.author, 'Document Author');
    });

    test('does not read Outline /Title when trailer has no /Info reference',
        () {
      const raw = '''
%PDF-1.4
1 0 obj
<< /Type /Catalog /Outlines 2 0 R >>
endobj
2 0 obj
<< /Title (Chapter one) >>
endobj
trailer
<< /Size 3 /Root 1 0 R >>
%%EOF
''';
      final meta =
          PdfMetadataParser.parseBytes(Uint8List.fromList(latin1.encode(raw)));
      expect(meta.title, isNull);
      expect(meta.author, isNull);
    });

    test('extracts /Info UTF-16BE hex string and escaped literal via trailer',
        () {
      const raw = '''
%PDF-1.4
2 0 obj
<< /Title <FEFF6D4B8BD5> /Author (Alice \\(Ed.\\)) >>
endobj
trailer
<< /Size 3 /Info 2 0 R >>
%%EOF
''';
      final meta =
          PdfMetadataParser.parseBytes(Uint8List.fromList(latin1.encode(raw)));
      expect(meta.title, '测试');
      expect(meta.author, 'Alice (Ed.)');
    });

    test('supports XRef stream dictionary /Info reference', () {
      const raw = '''
%PDF-1.5
4 0 obj
<< /Title (XRef Stream Title) /Author (Bob) >>
endobj
5 0 obj
<< /Type /XRef /Size 6 /Info 4 0 R /Length 0 >>
stream
endstream
endobj
%%EOF
''';
      final meta =
          PdfMetadataParser.parseBytes(Uint8List.fromList(latin1.encode(raw)));
      expect(meta.title, 'XRef Stream Title');
      expect(meta.author, 'Bob');
    });

    test('skips /Info parsing when trailer contains /Encrypt', () {
      const raw = '''
%PDF-1.5
2 0 obj
<< /Title (EncryptedGarbage) /Author (XYZ) >>
endobj
trailer
<< /Size 3 /Encrypt 5 0 R /Info 2 0 R >>
%%EOF
''';
      final meta =
          PdfMetadataParser.parseBytes(Uint8List.fromList(latin1.encode(raw)));
      expect(meta.title, isNull);
      expect(meta.author, isNull);
    });
  });

  group('PdfProgressSaveGuard fallback & targeted open semantics', () {
    test('preserves unparseable non-empty legacy position until user navigates',
        () {
      final guard = PdfProgressSaveGuard(
        rawLastReadPosition: 'epubcfi(/6/3)', // odd step -> invalid
      );
      final displayPage = guard.onDocumentReady(100);
      expect(displayPage, 1);
      expect(guard.initialPositionWasFallback, isTrue);
      // Automatic viewer settle callback on fallback page must NOT unlock saving.
      guard.onPageChanged(1);
      expect(guard.shouldPersistProgress, isFalse);

      // Once user navigates to another valid page, persistence unlocks.
      guard.onPageChanged(2);
      expect(guard.shouldPersistProgress, isTrue);
      expect(guard.currentPage, 2);
    });

    test('preserves out-of-range legacy position until user actively navigates',
        () {
      // Saved page 250 in a 100-page PDF
      final guard = PdfProgressSaveGuard(
        rawLastReadPosition: PdfLocator.encodePageCfi(250),
      );
      final displayPage = guard.onDocumentReady(100);
      expect(displayPage, 100);
      expect(guard.initialPositionWasFallback, isTrue);
      guard.onPageChanged(100); // auto clamp settle
      expect(guard.shouldPersistProgress, isFalse);

      guard.onPageChanged(99);
      expect(guard.shouldPersistProgress, isTrue);
      expect(guard.currentPage, 99);
    });

    test('never overwrites saved progress during targeted open from note', () {
      // Existing saved progress is page 20; note opens page 80.
      final guard = PdfProgressSaveGuard(
        rawLastReadPosition: PdfLocator.encodePageCfi(20),
        targetedCfi: PdfLocator.encodeSelectionAnchor(
          startPage: 80,
          startOffset: 10,
          endOffset: 25,
        ),
      );
      expect(guard.isTargetedOpen, isTrue);
      expect(guard.onDocumentReady(120), 80);
      guard.onPageChanged(85, explicitUserAction: true);
      expect(guard.shouldPersistProgress, isFalse);

      guard.promoteTarget(explicitlyRequested: false);
      expect(guard.shouldPersistProgress, isFalse);
      guard.promoteTarget(explicitlyRequested: true);
      expect(guard.shouldPersistProgress, isTrue);
      expect(guard.currentPage, 85);
    });

    test('never overwrites progress after password cancel and tracks retries',
        () {
      final guard = PdfProgressSaveGuard(
        rawLastReadPosition: PdfLocator.encodePageCfi(12),
      );
      expect(guard.onDocumentReady(80), 12);
      expect(guard.shouldPersistProgress, isTrue);
      guard.onPageChanged(15);
      guard.markSaveFailed();
      expect(guard.hasPendingRetry, isTrue);
      expect(guard.needsPersistence, isTrue);

      guard.markSaveSucceeded(15);
      expect(guard.hasPendingRetry, isFalse);
      expect(guard.needsPersistence, isFalse);

      guard.onPasswordCancelled();
      expect(guard.shouldPersistProgress, isFalse);
    });
  });

  group('PdfImportService error differentiation & atomic cover reset', () {
    Book makeTestBook(String filePath, String coverPath) => Book(
          id: 1,
          title: 'Test PDF',
          coverPath: coverPath,
          filePath: filePath,
          lastReadPosition: '',
          readingPercentage: 0,
          author: 'Author',
          isDeleted: false,
          rating: 0,
          createTime: DateTime(2026, 1, 1),
          updateTime: DateTime(2026, 1, 1),
        );

    test('separates password PDF, corrupt PDF, and cover render failure',
        () async {
      final dir = await Directory.systemTemp.createTemp('anx_pdf_imp_test_');
      try {
        final pdfFile = File('${dir.path}/sample.pdf');
        await pdfFile.writeAsBytes(
          _buildPdfWithInfoAndOutline(
            docTitle: 'Valid Title',
            docAuthor: 'Valid Author',
            outlineTitle: 'Chapter 1',
          ),
        );

        // 1. Password-protected PDF imports with placeholder cover.
        final encrypted = await PdfImportService.extractImportData(
          pdfFile,
          probeAndRenderCover: (_) async => const PdfCoverProbeResult(
            status: PdfCoverRenderStatus.passwordRequired,
          ),
        );
        expect(encrypted.isEncrypted, isTrue);
        expect(encrypted.coverBytes, isNull);
        expect(encrypted.title, 'Valid Title');

        // 2. Corrupt/unopenable PDF throws PdfImportException.
        await expectLater(
          () => PdfImportService.extractImportData(
            pdfFile,
            probeAndRenderCover: (_) async => throw const PdfImportException(
              PdfImportFailureKind.corruptOrUnreadable,
              'corrupt file',
            ),
          ),
          throwsA(
            isA<PdfImportException>().having(
              (e) => e.kind,
              'kind',
              PdfImportFailureKind.corruptOrUnreadable,
            ),
          ),
        );

        // 3. Valid PDF with cover render failure succeeds with flag.
        final renderFailed = await PdfImportService.extractImportData(
          pdfFile,
          probeAndRenderCover: (_) async => const PdfCoverProbeResult(
            status: PdfCoverRenderStatus.renderFailed,
            error: 'codec error',
          ),
        );
        expect(renderFailed.isEncrypted, isFalse);
        expect(renderFailed.coverRenderFailed, isTrue);
        expect(renderFailed.coverBytes, isNull);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('resetPdfBookCover preserves old cover when disk write or DB fails',
        () async {
      final dir = await Directory.systemTemp.createTemp('anx_pdf_cov_test_');
      try {
        final pdfFile = File('${dir.path}/book.pdf');
        await pdfFile.writeAsBytes([0x25, 0x50, 0x44, 0x46]);
        final oldCoverFile = File('${dir.path}/cover/old.jpg');
        await oldCoverFile.parent.create(recursive: true);
        await oldCoverFile.writeAsBytes([1, 2, 3]);

        // Case A: cover disk write fails -> DB untouched, old cover preserved.
        final bookA = makeTestBook('file/book.pdf', 'cover/old.jpg');
        bool dbCalledA = false;
        final deletedA = <String>[];
        final okA = await PdfImportService.resetPdfBookCover(
          bookA,
          sourceFilePathOverride: pdfFile.path,
          resolveBasePath: (rel) => '${dir.path}/$rel',
          renderCover: (_) async => Uint8List.fromList([9, 8, 7]),
          saveCoverFile: (_, __) async => null,
          updateBook: (_) async => dbCalledA = true,
          deleteFile: (p) async => deletedA.add(p),
        );
        expect(okA, isFalse);
        expect(dbCalledA, isFalse);
        expect(bookA.coverPath, 'cover/old.jpg');
        expect(deletedA, isEmpty);
        expect(await oldCoverFile.exists(), isTrue);

        // Case B: DB update fails -> rolls back coverPath, cleans new file,
        // preserves old cover.
        final bookB = makeTestBook('file/book.pdf', 'cover/old.jpg');
        final deletedB = <String>[];
        final okB = await PdfImportService.resetPdfBookCover(
          bookB,
          sourceFilePathOverride: pdfFile.path,
          resolveBasePath: (rel) => '${dir.path}/$rel',
          renderCover: (_) async => Uint8List.fromList([9, 8, 7]),
          saveCoverFile: (_, base) async => '$base.jpg',
          updateBook: (_) async => throw Exception('sqlite busy'),
          deleteFile: (p) async => deletedB.add(p),
        );
        expect(okB, isFalse);
        expect(bookB.coverPath, 'cover/old.jpg');
        expect(deletedB.length, 1);
        expect(deletedB.single, isNot(oldCoverFile.path));
        expect(await oldCoverFile.exists(), isTrue);

        // Case C: both disk write & DB update succeed -> old cover deleted last.
        final bookC = makeTestBook('file/book.pdf', 'cover/old.jpg');
        final events = <String>[];
        final okC = await PdfImportService.resetPdfBookCover(
          bookC,
          sourceFilePathOverride: pdfFile.path,
          resolveBasePath: (rel) => '${dir.path}/$rel',
          renderCover: (_) async => Uint8List.fromList([9, 8, 7]),
          saveCoverFile: (_, base) async {
            events.add('write');
            return '$base.jpg';
          },
          updateBook: (_) async => events.add('db'),
          deleteFile: (p) async {
            events.add('delete:$p');
          },
        );
        expect(okC, isTrue);
        expect(events, ['write', 'db', 'delete:${oldCoverFile.path}']);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('PdfAnnotationManager single-page grounding', () {
    test('verifies exact UTF-16 range and re-anchors unique drift safely', () {
      const pageText = 'Alpha beta gamma. Unique phrase here. End.';
      final exact = PdfAnnotationManager.resolveSinglePageTextSpan(
        fullText: pageText,
        startOffset: 18,
        endOffset: 36,
        expectedContent: 'Unique phrase here',
      );
      expect(exact.status, PdfAnnotationResolveStatus.exact);
      expect(exact.startOffset, 18);
      expect(exact.endOffset, 36);

      // Stale offset -> unique re-anchor succeeds.
      final reanchored = PdfAnnotationManager.resolveSinglePageTextSpan(
        fullText: pageText,
        startOffset: 0,
        endOffset: 10,
        expectedContent: 'Unique phrase here',
      );
      expect(reanchored.status, PdfAnnotationResolveStatus.reanchored);
      expect(
        pageText.substring(reanchored.startOffset!, reanchored.endOffset!),
        'Unique phrase here',
      );
    });

    test('refuses ambiguous repeated phrases and detects missing/empty text',
        () {
      const repeated = 'Hello world. Something else. Hello world.';
      final ambiguous = PdfAnnotationManager.resolveSinglePageTextSpan(
        fullText: repeated,
        startOffset: 10,
        endOffset: 20,
        expectedContent: 'Hello world',
      );
      expect(ambiguous.status, PdfAnnotationResolveStatus.ambiguous);
      expect(ambiguous.isResolved, isFalse);

      final notFound = PdfAnnotationManager.resolveSinglePageTextSpan(
        fullText: repeated,
        startOffset: 0,
        endOffset: 5,
        expectedContent: 'Nonexistent excerpt',
      );
      expect(notFound.status, PdfAnnotationResolveStatus.notFound);

      final noText = PdfAnnotationManager.resolveSinglePageTextSpan(
        fullText: '   \n\t ',
        startOffset: 0,
        endOffset: 3,
        expectedContent: 'abc',
      );
      expect(noText.status, PdfAnnotationResolveStatus.noTextLayer);
    });
  });

  group('PdfBackgroundSearchService explicit states', () {
    test('marks completed=false and status=result_limit_reached on maxResults',
        () async {
      final pages = [
        'Page 1 contains target keyword',
        'Page 2 contains target keyword',
        'Page 3 contains target keyword',
      ];
      final res = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'Sample',
        keyword: 'target',
        totalPages: pages.length,
        loadPageText: (i) async => pages[i],
        maxResults: 2,
        maxSnippets: 3,
        maxCharacters: 200,
        timeout: const Duration(seconds: 5),
      );
      expect(res['completed'], isFalse);
      expect(res['status'], 'result_limit_reached');
      expect((res['results'] as List).length, 2);
      expect(res['firstMatchDurationMs'], isNotNull);
    });

    test('distinguishes no_text_layer, no_matches, cancelled, and timeout',
        () async {
      final scanned = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'Scanned',
        keyword: 'hello',
        totalPages: 3,
        loadPageText: (_) async => '   ',
        maxResults: 10,
        maxSnippets: 3,
        maxCharacters: 200,
        timeout: const Duration(seconds: 5),
      );
      expect(scanned['completed'], isTrue);
      expect(scanned['status'], 'no_text_layer');

      final noMatch = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'TextBook',
        keyword: 'absent',
        totalPages: 2,
        loadPageText: (i) async => 'Page $i text content',
        maxResults: 10,
        maxSnippets: 3,
        maxCharacters: 200,
        timeout: const Duration(seconds: 5),
      );
      expect(noMatch['completed'], isTrue);
      expect(noMatch['status'], 'no_matches');

      final token = PdfSearchCancelToken();
      final cancelled = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'LongBook',
        keyword: 'alpha',
        totalPages: 5,
        loadPageText: (i) async {
          if (i == 1) token.cancel();
          return 'Page $i alpha';
        },
        maxResults: 10,
        maxSnippets: 3,
        maxCharacters: 200,
        timeout: const Duration(seconds: 5),
        cancelToken: token,
      );
      expect(cancelled['completed'], isFalse);
      expect(cancelled['status'], 'cancelled');

      final timedOut = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'SlowBook',
        keyword: 'alpha',
        totalPages: 5,
        loadPageText: (i) async {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          return 'Page $i alpha';
        },
        maxResults: 10,
        maxSnippets: 3,
        maxCharacters: 200,
        timeout: const Duration(milliseconds: 10),
      );
      expect(timedOut['completed'], isFalse);
      expect(timedOut['status'], 'timeout');
    });
  });

  group('MD5Service streaming hash', () {
    test('matches digest of full bytes without loading entire file', () async {
      final dir = await Directory.systemTemp.createTemp('anx_md5_test_');
      try {
        final file = File('${dir.path}/sample.bin');
        final data =
            Uint8List.fromList(List<int>.generate(200000, (i) => i % 251));
        await file.writeAsBytes(data);

        final expected = md5.convert(data).toString();
        final actual = await MD5Service.calculateFileMd5(file.path);
        expect(actual, expected);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('PdfTtsAdapter sentence splitting', () {
    test('splits Chinese and English text while preserving exact offsets', () {
      const text = '第一句话。第二句话！Hello world. Next line?\n最后一句';
      final spans = PdfTtsAdapter.splitStructuredTextIntoSentences(3, text);
      expect(spans.length, 5);
      expect(spans[0].text, '第一句话。');
      expect(text.substring(spans[0].start, spans[0].end), '第一句话。');
      expect(spans[1].text, '第二句话！');
      expect(spans[2].text, 'Hello world.');
      expect(spans[3].text, 'Next line?');
      expect(spans[4].text, '最后一句');
      expect(spans[0].cfi, 'pdf-sel:v1:p=3&s=0&e=5');
    });

    test('returns empty list for scanned/blank pages', () {
      expect(
        PdfTtsAdapter.splitStructuredTextIntoSentences(1, '   \n\t  '),
        isEmpty,
      );
    });

    test('joins soft lines while keeping paragraphs and table rows aligned',
        () {
      const text = '校正后的扫描页第一行\n接续第二行。\n\n表头 A\n表头 B\n\n甲\n乙';
      final spans = PdfTtsAdapter.splitStructuredTextIntoSentences(4, text);
      expect(spans.map((span) => span.text), [
        '校正后的扫描页第一行 接续第二行。',
        '表头 A 表头 B',
        '甲 乙',
      ]);
      for (final span in spans) {
        expect(
            text
                .substring(span.start, span.end)
                .replaceAll(RegExp(r'\s+'), ' '),
            span.text);
      }
    });
  });

  group('PdfConfig persistence', () {
    test('round-trips JSON and handles malformed input safely', () {
      const config = PdfConfig(
        viewMode: PdfViewMode.facingPages,
        colorMode: PdfColorMode.darkInvert,
        coverPageSeparate: false,
      );
      final restored = PdfConfig.fromJsonString(config.toJsonString());
      expect(restored.viewMode, PdfViewMode.facingPages);
      expect(restored.colorMode, PdfColorMode.darkInvert);
      expect(restored.coverPageSeparate, isFalse);

      final fallback = PdfConfig.fromJsonString('{broken');
      expect(fallback.viewMode, PdfViewMode.verticalScroll);
      expect(fallback.colorMode, PdfColorMode.original);
      expect(fallback.coverPageSeparate, isTrue);
      expect(fallback.marginCropMode, PdfMarginCropMode.off);
      expect(fallback.manualCropPercent, closeTo(0.08, 0.0001));
      expect(fallback.reflowFontSize, closeTo(18.0, 0.0001));

      const phase3 = PdfConfig(
        viewMode: PdfViewMode.verticalScroll,
        colorMode: PdfColorMode.sepia,
        marginCropMode: PdfMarginCropMode.manual,
        manualCropPercent: 0.14,
        reflowFontSize: 22.0,
        rotationQuarterTurns: 3,
        readingDirection: PdfReadingDirection.rtl,
        horizontalScrollLock: true,
        useOddEvenCrop: false,
      );
      final restored3 = PdfConfig.fromJsonString(phase3.toJsonString());
      expect(restored3.marginCropMode, PdfMarginCropMode.manual);
      expect(restored3.manualCropPercent, closeTo(0.14, 0.0001));
      expect(restored3.reflowFontSize, closeTo(22.0, 0.0001));
      expect(restored3.rotationQuarterTurns, 3);
      expect(restored3.readingDirection, PdfReadingDirection.rtl);
      expect(restored3.horizontalScrollLock, isTrue);
      expect(restored3.useOddEvenCrop, isFalse);
      expect(phase3.copyWith(rotationQuarterTurns: -1).rotationQuarterTurns, 3);
      expect(phase3.copyWith(rotationQuarterTurns: 5).rotationQuarterTurns, 1);
    });

    test('per-book PdfConfig overrides isolate books and reset cleanly',
        () async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();

      const globalDefault = PdfConfig(
        viewMode: PdfViewMode.verticalScroll,
        colorMode: PdfColorMode.original,
      );
      Prefs().pdfConfig = globalDefault;

      expect(Prefs().hasCustomPdfConfigForBook(101), isFalse);
      expect(
          Prefs().pdfConfigForBook(101).viewMode, PdfViewMode.verticalScroll);

      const paperConfig = PdfConfig(
        viewMode: PdfViewMode.facingPages,
        readingDirection: PdfReadingDirection.rtl,
        rotationQuarterTurns: 1,
        marginCropMode: PdfMarginCropMode.auto,
      );
      Prefs().savePdfConfigForBook(101, paperConfig);

      expect(Prefs().hasCustomPdfConfigForBook(101), isTrue);
      expect(Prefs().hasCustomPdfConfigForBook(202), isFalse);
      expect(Prefs().pdfConfigForBook(101).viewMode, PdfViewMode.facingPages);
      expect(
        Prefs().pdfConfigForBook(101).readingDirection,
        PdfReadingDirection.rtl,
      );
      expect(Prefs().pdfConfigForBook(101).rotationQuarterTurns, 1);
      // Other book still inherits global default untouched.
      expect(
          Prefs().pdfConfigForBook(202).viewMode, PdfViewMode.verticalScroll);

      Prefs().resetPdfConfigForBook(101);
      expect(Prefs().hasCustomPdfConfigForBook(101), isFalse);
      expect(
          Prefs().pdfConfigForBook(101).viewMode, PdfViewMode.verticalScroll);
    });
  });

  group('Phase 3+: Odd/even crop, 2-column reflow, nav history, zoom & keys',
      () {
    test('PdfOddEvenCropCache tracks asymmetric odd/even gutters separately',
        () {
      final cache = PdfOddEvenCropCache();
      // Odd page has wide left binding gutter -> content shifted right [0.22..0.92]
      cache.recordPageBounds(1, const Rect.fromLTRB(0.22, 0.10, 0.92, 0.90));
      // Even page has wide right binding gutter -> content shifted left [0.08..0.78]
      cache.recordPageBounds(2, const Rect.fromLTRB(0.08, 0.10, 0.78, 0.90));
      // Blank full-page fallback on page 3 should NOT destroy odd parity union.
      cache.recordPageBounds(3, const Rect.fromLTRB(0.0, 0.0, 1.0, 1.0));

      final oddPage5 = cache.boundsForPage(5, useOddEven: true);
      final evenPage4 = cache.boundsForPage(4, useOddEven: true);
      expect(oddPage5, isNotNull);
      expect(evenPage4, isNotNull);
      expect(oddPage5!.center.dx, greaterThan(0.55));
      expect(evenPage4!.center.dx, lessThan(0.45));
      expect(cache.boundsForPage(5, useOddEven: false), isNull);
    });

    test('PdfReflowFormatter reorders two-column academic paper cleanly', () {
      // 600pt-wide page: spanning title at top (y=780), left col x=[50..270],
      // right col x=[330..550], spanning footer at bottom (y=40).
      final frags = <PdfReflowFragment>[
        const PdfReflowFragment(
          text: 'Quantum Paper Title',
          left: 120,
          right: 480,
          top: 790,
          bottom: 770,
        ),
        // Interleaved PDF stream order (left line 1, right line 1, left line 2, ...)
        const PdfReflowFragment(
            text: 'Left one', left: 50, right: 260, top: 720, bottom: 706),
        const PdfReflowFragment(
            text: 'Right one', left: 330, right: 540, top: 720, bottom: 706),
        const PdfReflowFragment(
            text: 'Left two', left: 50, right: 260, top: 700, bottom: 686),
        const PdfReflowFragment(
            text: 'Right two', left: 330, right: 540, top: 700, bottom: 686),
        const PdfReflowFragment(
            text: 'Left three', left: 50, right: 260, top: 680, bottom: 666),
        const PdfReflowFragment(
            text: 'Right three', left: 330, right: 540, top: 680, bottom: 666),
        const PdfReflowFragment(
            text: 'Left four.', left: 50, right: 260, top: 660, bottom: 646),
        const PdfReflowFragment(
            text: 'Right four.', left: 330, right: 540, top: 660, bottom: 646),
        const PdfReflowFragment(
          text: 'Footer 2026',
          left: 200,
          right: 400,
          top: 50,
          bottom: 38,
        ),
      ];

      final gutter =
          PdfReflowFormatter.detectTwoColumnSplit(frags, pageWidth: 600);
      expect(gutter, isNotNull);
      expect(gutter!, inInclusiveRange(250, 350));

      final paragraphs =
          PdfReflowFormatter.formatStructuredFragments(frags, pageWidth: 600);
      expect(paragraphs, [
        'Quantum Paper Title',
        'Left one Left two Left three Left four.',
        'Right one Right two Right three Right four.',
        'Footer 2026',
      ]);
    });

    test('PdfNavigationHistory & PdfZoomHelper work deterministically', () {
      final history = PdfNavigationHistory(maxEntries: 3);
      history.push(1);
      history.push(1); // dedup consecutive identical page
      expect(history.backCount, 1);
      history.push(5);
      history.push(12);
      history.push(20); // evicts oldest (1)
      expect(history.backCount, 3);
      expect(history.popBack(40), 20);
      expect(history.canGoForward, isTrue);
      expect(history.popForward(20), 40);
      expect(history.canGoForward, isFalse);

      expect(
        PdfZoomHelper.resolveDoubleTapZoom(
          currentZoom: 1.0,
          baselineZoom: 1.0,
        ),
        closeTo(2.0, 0.001),
      );
      expect(
        PdfZoomHelper.resolveDoubleTapZoom(
          currentZoom: 2.0,
          baselineZoom: 1.2,
        ),
        closeTo(1.2, 0.001),
      );
      expect(PdfZoomHelper.formatZoomPercent(1.254), '125%');
    });

    test('PdfKeyboardHandler maps desktop shortcuts, Esc, and RTL arrows', () {
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.keyF,
          physicalKey: PhysicalKeyboardKey.keyF,
          isControlOrMetaPressed: true,
          isAltPressed: false,
          chromeHidden: false,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.openSearch,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.keyG,
          physicalKey: PhysicalKeyboardKey.keyG,
          isControlOrMetaPressed: true,
          isAltPressed: false,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.openJumpToPage,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.equal,
          physicalKey: PhysicalKeyboardKey.equal,
          isControlOrMetaPressed: true,
          isAltPressed: false,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.zoomIn,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.digit0,
          physicalKey: PhysicalKeyboardKey.digit0,
          isControlOrMetaPressed: true,
          isAltPressed: false,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.resetZoom,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.escape,
          physicalKey: PhysicalKeyboardKey.escape,
          isControlOrMetaPressed: false,
          isAltPressed: false,
          chromeHidden: false,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.dismissOverlay,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.arrowLeft,
          physicalKey: PhysicalKeyboardKey.arrowLeft,
          isControlOrMetaPressed: false,
          isAltPressed: true,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
        ),
        PdfKeyboardAction.historyBack,
      );
      // RTL arrow inversion: ArrowRight goes to previous page, ArrowLeft goes next.
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.arrowRight,
          physicalKey: PhysicalKeyboardKey.arrowRight,
          isControlOrMetaPressed: false,
          isAltPressed: false,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
          isRightToLeft: true,
        ),
        PdfKeyboardAction.prevPage,
      );
      expect(
        PdfKeyboardHandler.resolveKeyDown(
          logicalKey: LogicalKeyboardKey.arrowLeft,
          physicalKey: PhysicalKeyboardKey.arrowLeft,
          isControlOrMetaPressed: false,
          isAltPressed: false,
          chromeHidden: true,
          keyboardShortcutTurnPage: false,
          volumeKeyTurnPage: false,
          isRightToLeft: true,
        ),
        PdfKeyboardAction.nextPage,
      );
    });
  });

  group('Phase 3: Cross-page annotations, margin cropper & text reflow', () {
    test('verifyCrossPageText verifies multi-page spans and rejects mismatch',
        () {
      const p1 = 'Intro text. Cross-page excerpt starts here';
      const p2 = 'continues across the middle page';
      const p3 = 'and ends cleanly. Trailing text.';

      final ok = PdfAnnotationManager.verifyCrossPageText(
        pageFullTexts: [p1, p2, p3],
        startOffset: 12,
        endOffset: 17,
        expectedContent:
            'Cross-page excerpt starts here continues across the middle page and ends cleanly.',
      );
      expect(ok, PdfAnnotationResolveStatus.exact);

      final mismatched = PdfAnnotationManager.verifyCrossPageText(
        pageFullTexts: [p1, p3],
        startOffset: 12,
        endOffset: 17,
        expectedContent: 'Different altered text',
      );
      expect(mismatched, PdfAnnotationResolveStatus.notFound);
    });

    test('PdfMarginCropper detects ink bounds and ignores stray scan dust', () {
      const w = 100;
      const h = 100;
      final bgra = Uint8List(w * h * 4);
      // Fill white background (255, 255, 255, 255)
      for (int i = 0; i < bgra.length; i++) {
        bgra[i] = 255;
      }
      // Single stray dust pixel at (2, 2) should be ignored.
      final dustIdx = (2 * w + 2) * 4;
      bgra[dustIdx] = 0;
      bgra[dustIdx + 1] = 0;
      bgra[dustIdx + 2] = 0;

      // Dark text block in x=[20..79], y=[15..84]
      for (int y = 15; y < 85; y++) {
        for (int x = 20; x < 80; x++) {
          final idx = (y * w + x) * 4;
          bgra[idx] = 20;
          bgra[idx + 1] = 20;
          bgra[idx + 2] = 20;
        }
      }

      final bounds = PdfMarginCropper.detectContentBoundsFromBgra(bgra, w, h);
      expect(bounds.left, closeTo(0.182, 0.02));
      expect(bounds.right, closeTo(0.818, 0.02));
      expect(bounds.top, closeTo(0.132, 0.02));
      expect(bounds.bottom, closeTo(0.868, 0.02));

      final autoTransform = PdfMarginCropper.computeAutoCropTransform(bounds);
      expect(autoTransform.zoomFactor, greaterThan(1.4));
      expect(autoTransform.centerXRatio, closeTo(0.5, 0.02));

      final manualTransform = PdfMarginCropper.computeManualCropTransform(0.10);
      expect(manualTransform.zoomFactor, closeTo(1.25, 0.001));
    });

    test('PdfReflowFormatter joins wraps, de-hyphenates Latin, preserves CJK',
        () {
      const raw =
          'This is a long sen-\ntence wrapped across lines.\n\n第一行中文\n第二行紧接着。\n  新段落开始。';
      final paragraphs = PdfReflowFormatter.formatPageParagraphs(raw);
      expect(paragraphs, [
        'This is a long sentence wrapped across lines.',
        '第一行中文第二行紧接着。',
        '新段落开始。',
      ]);
    });
  });

  group('SyncRequestQueue direction preservation', () {
    test(
        'keeps manual download direction intact when queued alongside auto upload',
        () {
      final queue = SyncRequestQueue();
      queue.enqueue(
        SyncDirection.upload,
        SyncTrigger.auto,
        enqueuedAtRevision: 2,
      );
      queue.enqueue(
        SyncDirection.download,
        SyncTrigger.manual,
        enqueuedAtRevision: 2,
      );

      expect(queue.length, 2);
      final first = queue.takeNext()!;
      expect(first.direction, SyncDirection.download);
      expect(first.trigger, SyncTrigger.manual);

      // After manual download succeeds at rev 2, superseded pre-download auto
      // upload is discarded, while a newer rev 3 auto upload would be kept.
      queue.enqueue(
        SyncDirection.upload,
        SyncTrigger.auto,
        enqueuedAtRevision: 3,
      );
      queue.discardSupersededAutoRequests(2);
      expect(queue.length, 1);
      final second = queue.takeNext()!;
      expect(second.direction, SyncDirection.upload);
      expect(second.enqueuedAtRevision, 3);
    });
  });

  group('Production BookDao & Sync.syncData SQLite consistency', () {
    late Directory tempRoot;
    late ProviderContainer container;
    late Sync syncNotifier;
    late _InMemorySyncClient fakeClient;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      // Sync() is a process-wide singleton Notifier; bind it to one container
      // for the group so Riverpod never rebinds a disposed Notifier.
      container = ProviderContainer();
      syncNotifier = container.read(syncProvider.notifier);
    });

    tearDownAll(() {
      syncNotifier.resetSyncCoordinationForTesting();
      container.dispose();
    });

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_pdf_sync_int_');
      await Directory(p.join(tempRoot.path, 'databases'))
          .create(recursive: true);
      await Directory(p.join(tempRoot.path, 'cache')).create(recursive: true);
      await Directory(p.join(tempRoot.path, 'file')).create(recursive: true);
      await Directory(p.join(tempRoot.path, 'cover')).create(recursive: true);

      testDocumentsPathOverride = tempRoot.path;
      documentPath = tempRoot.path;
      testCacheDirOverride = Directory(p.join(tempRoot.path, 'cache'));

      SharedPreferences.setMockInitialValues({
        'webdavStatus': true,
        'autoSync': true,
        'onlySyncWhenWifi': false,
        'syncCompletedToast': false,
      });
      await Prefs().initPrefs();
      await DBHelper.close();
      PdfPersistenceCoordinator.instance.resetForTesting();

      fakeClient = _InMemorySyncClient(tempDir: tempRoot);
      Prefs().syncV2Enabled = false;
      SyncClientFactory.setClientForTesting(fakeClient);
      syncNotifier.resetSyncCoordinationForTesting();
    });

    tearDown(() async {
      syncNotifier.resetSyncCoordinationForTesting();
      await syncNotifier.closeSyncV2StoreForTesting();
      SyncClientFactory.resetCurrentClient();
      PdfPersistenceCoordinator.instance.resetForTesting();
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      documentPath = '';
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<Book> seedBookInLocalDb({
      String title = 'Local Book',
      String coverPath = 'cover/orig.jpg',
      String filePath = 'file/book.pdf',
      String lastReadPosition = 'epubcfi(/6/20)',
      double readingPercentage = 0.10,
      int groupId = 0,
      String md5 = 'abc123md5',
    }) async {
      await File(p.join(tempRoot.path, filePath)).writeAsBytes([1, 2, 3, 4]);
      await File(p.join(tempRoot.path, coverPath)).writeAsBytes([5, 6, 7, 8]);
      final book = Book(
        id: -1,
        title: title,
        coverPath: coverPath,
        filePath: filePath,
        lastReadPosition: lastReadPosition,
        readingPercentage: readingPercentage,
        author: 'Author',
        isDeleted: false,
        rating: 0,
        groupId: groupId,
        md5: md5,
        createTime: DateTime(2026, 1, 1),
        updateTime: DateTime(2026, 1, 1),
      );
      book.id = await bookDao.insertBook(book);
      return book;
    }

    test(
        'cross-page retry updates ONLY progress columns and preserves newer metadata edits',
        () async {
      final readerBook = await seedBookInLocalDb(
        title: 'Original Title',
        coverPath: 'cover/old.jpg',
        lastReadPosition: PdfLocator.encodePageCfi(10),
        groupId: 0,
      );

      // 1. First write attempt fails -> pending page 42 retained at app level,
      //    shared Book stays at page 10.
      bool failNextWrite = true;
      final coordinator = PdfPersistenceCoordinator(
        retryDelay: Duration.zero,
        updateReadingProgress: ({
          required int bookId,
          required String lastReadPosition,
          required double readingPercentage,
          required DateTime updateTime,
          required String expectedFilePath,
          String? expectedMd5,
        }) async {
          if (failNextWrite) {
            throw Exception('sqlite busy');
          }
          return bookDao.updateReadingProgress(
            bookId: bookId,
            lastReadPosition: lastReadPosition,
            readingPercentage: readingPercentage,
            updateTime: updateTime,
            expectedFilePath: expectedFilePath,
            expectedMd5: expectedMd5,
          );
        },
        insertReadingTime: (_, __, ___) async {},
      );

      final sessionToken = Object();
      coordinator.registerActiveSession(
        sessionToken,
        () => PdfActiveSessionSnapshot(
          progress: PendingPdfProgress(
            book: readerBook,
            pageNumber: 42,
            lastReadPosition: PdfLocator.encodePageCfi(42),
            readingPercentage: 0.42,
            updateTime: DateTime(2026, 1, 2),
          ),
        ),
      );
      coordinator.captureActiveSessionSnapshot();
      coordinator.unregisterActiveSession(sessionToken);

      final firstFlush = await coordinator.flushAll();
      expect(firstFlush.allSucceeded, isFalse);
      expect(readerBook.lastReadPosition, PdfLocator.encodePageCfi(10));
      expect(coordinator.pendingProgressForBook(readerBook.id)?.pageNumber, 42);

      // 2. Meanwhile user edits title, cover, and group via another Book object.
      final editedBook = await bookDao.selectBookById(readerBook.id);
      editedBook.title = 'Edited Title';
      editedBook.coverPath = 'cover/new.jpg';
      editedBook.groupId = 3;
      await bookDao.updateBook(editedBook);

      // 3. DB recovers -> retry writes ONLY progress columns via BookDao.
      failNextWrite = false;
      final retryFlush = await coordinator.flushAll();
      expect(retryFlush.allSucceeded, isTrue);
      expect(coordinator.pendingProgressForBook(readerBook.id), isNull);

      final persisted = await bookDao.selectBookById(readerBook.id);
      expect(persisted.lastReadPosition, PdfLocator.encodePageCfi(42));
      expect(persisted.readingPercentage, closeTo(0.42, 0.0001));
      expect(persisted.title, 'Edited Title');
      expect(persisted.coverPath, 'cover/new.jpg');
      expect(persisted.groupId, 3);

      // 4. Identity check: if book is marked deleted, partial update returns false.
      persisted.isDeleted = true;
      await bookDao.updateBook(persisted);
      final updatedDeleted = await bookDao.updateReadingProgress(
        bookId: persisted.id,
        lastReadPosition: PdfLocator.encodePageCfi(99),
        readingPercentage: 0.99,
        updateTime: DateTime(2026, 1, 3),
        expectedFilePath: persisted.filePath,
        expectedMd5: persisted.md5,
      );
      expect(updatedDeleted, isFalse);
    });

    test('immediate PDF exit flushes a promoted targeted position', () async {
      final readerBook = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(3),
        readingPercentage: 0.03,
      );
      final coordinator = PdfPersistenceCoordinator(
        retryDelay: Duration.zero,
        insertReadingTime: (_, __, ___) async {},
      );
      final sessionToken = Object();
      coordinator.registerActiveSession(
        sessionToken,
        () => PdfActiveSessionSnapshot(
          progress: PendingPdfProgress(
            book: readerBook,
            pageNumber: 12,
            lastReadPosition: PdfLocator.encodePageCfi(12),
            readingPercentage: 0.12,
            updateTime: DateTime(2026, 1, 2),
          ),
        ),
      );

      // Mirrors route exit: capture synchronously, detach, then await the
      // coordinator's SQLite flush before the caller reopens the book.
      coordinator.captureActiveSessionSnapshot();
      coordinator.unregisterActiveSession(sessionToken);
      final result = await coordinator.flushAll();
      expect(result.allSucceeded, isTrue);
      final reopened = await bookDao.selectBookById(readerBook.id);
      expect(reopened.lastReadPosition, PdfLocator.encodePageCfi(12));
      expect(reopened.readingPercentage, closeTo(0.12, 0.0001));
    });

    test(
        'real Sync.syncData: follow-up upload within <5s after Round 1 uploads Page 55 snapshot',
        () async {
      final book = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(10),
      );

      // Pause Round 1 DB upload mid-flight so user can turn to Page 55 and exit.
      final round1UploadStarted = Completer<void>();
      final allowRound1UploadFinish = Completer<void>();
      fakeClient.pauseFirstDbUpload(
        started: round1UploadStarted,
        release: allowRound1UploadFinish,
      );

      final round1Future = syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );
      await round1UploadStarted.future;

      // While Round 1 is uploading Page 10, user commits Page 55 (< 1s later)
      // and triggers PDF exit upload -> queued while _syncInFlight == true.
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      final flushRes = await PdfPersistenceCoordinator.instance.flushAll();
      expect(flushRes.allSucceeded, isTrue);
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);

      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );

      // Release Round 1 -> Round 2 must NOT be dropped by the 5-second dedup!
      allowRound1UploadFinish.complete();
      await round1Future;
      await syncNotifier.waitUntilSyncQueueIdleForTesting();

      expect(fakeClient.uploadedDbPositions.length, 2);
      expect(fakeClient.uploadedDbPositions[0], PdfLocator.encodePageCfi(10));
      expect(fakeClient.uploadedDbPositions[1], PdfLocator.encodePageCfi(55));
      expect(
        PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit,
        isFalse,
      );
    });

    test(
        'real Sync.syncData: PDF exit during standalone downloadFile drains queue and uploads Page 55',
        () async {
      final book = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(10),
      );
      // Seed matching DB row for other.pdf so SyncStatus.pathToBookId resolves it.
      await seedBookInLocalDb(
        title: 'Other PDF',
        filePath: 'file/other.pdf',
        coverPath: 'cover/other.jpg',
        lastReadPosition: PdfLocator.encodePageCfi(1),
        md5: 'other123md5',
      );
      fakeClient.seedRemoteFile('anx/data/file/other.pdf', Uint8List(32));

      final downloadStarted = Completer<void>();
      final allowDownloadFinish = Completer<void>();
      fakeClient.pauseNextFileDownload(
        started: downloadStarted,
        release: allowDownloadFinish,
      );

      // Start standalone single-book download (outside syncData).
      final standaloneDownloadFuture = syncNotifier.downloadFile(
        'anx/data/file/other.pdf',
        p.join(tempRoot.path, 'file', 'other.pdf'),
      );
      await downloadStarted.future;

      // User turns to Page 55 and exits PDF while standalone download is active.
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      await PdfPersistenceCoordinator.instance.flushAll();

      // Queued behind standalone file transfer.
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );
      expect(fakeClient.uploadedDbPositions, isEmpty);

      // When standalone download finishes, queue drains and uploads Page 55!
      allowDownloadFinish.complete();
      await standaloneDownloadFuture;
      await syncNotifier.waitUntilSyncQueueIdleForTesting();

      expect(fakeClient.uploadedDbPositions, [PdfLocator.encodePageCfi(55)]);
    });

    test(
        'real Sync.syncData: concurrent manual download + PDF auto upload preserves manual download and never overwrites remote',
        () async {
      // 1. Build a valid remote DB snapshot where the book is at Page 7.
      final book = await seedBookInLocalDb(
        title: 'Remote Book',
        lastReadPosition: PdfLocator.encodePageCfi(7),
        readingPercentage: 0.07,
      );
      // Seed matching DB row for other.pdf so SyncStatus.pathToBookId resolves it.
      await seedBookInLocalDb(
        title: 'Other PDF',
        filePath: 'file/other.pdf',
        coverPath: 'cover/other.jpg',
        lastReadPosition: PdfLocator.encodePageCfi(1),
        md5: 'other456md5',
      );
      final remoteSnapshotPath = await DBHelper.prepareUploadSnapshot();
      final remoteDbBytes = await File(remoteSnapshotPath).readAsBytes();
      await File(remoteSnapshotPath).delete();
      fakeClient.seedRemoteDb(
        'anx/database$currentDbVersion.db',
        remoteDbBytes,
        mTime: DateTime.now().subtract(const Duration(minutes: 10)),
      );
      fakeClient.seedRemoteFile('anx/data/file/other.pdf', Uint8List(16));

      // 2. Advance local DB to Page 55 via PdfPersistenceCoordinator (newer
      //    timestamp AND active unuploaded PDF commit revision!).
      book.title = 'Local Book';
      await bookDao.updateBook(book);
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      await PdfPersistenceCoordinator.instance.flushAll();
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);

      // 3. Hold sync busy via standalone file download so both requests enqueue.
      final gateStarted = Completer<void>();
      final allowGateFinish = Completer<void>();
      fakeClient.pauseNextFileDownload(
        started: gateStarted,
        release: allowGateFinish,
      );
      final holdFuture = syncNotifier.downloadFile(
        'anx/data/file/other.pdf',
        p.join(tempRoot.path, 'file', 'other.pdf'),
      );
      await gateStarted.future;

      // Enqueue PDF auto-upload AND explicit manual download concurrently.
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );
      await syncNotifier.syncData(
        SyncDirection.download,
        null,
        trigger: SyncTrigger.manual,
      );

      // Release gate -> manual download executes FIRST with exact download
      // direction, replacing local DB with Remote Book (Page 7) and NEVER
      // uploading Local Book (Page 55) over remote!
      allowGateFinish.complete();
      await holdFuture;
      await syncNotifier.waitUntilSyncQueueIdleForTesting();

      expect(fakeClient.dbDownloadCount, 1);
      expect(fakeClient.uploadedDbPositions, isEmpty);
      expect(
        PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit,
        isFalse,
      );

      final localAfter = await bookDao.selectBookById(book.id);
      expect(localAfter.title, 'Remote Book');
      expect(localAfter.lastReadPosition, PdfLocator.encodePageCfi(7));
    });

    test(
        'real Sync.syncData: two devices updating within <5s with different ETags triggers conflict dialog and never auto-overwrites remote',
        () async {
      final book = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(10),
      );

      // 1. Device A performs initial upload -> records ETag & timestamp.
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );
      expect(fakeClient.uploadedDbPositions, [PdfLocator.encodePageCfi(10)]);
      final deviceAEtag = Prefs().lastUploadBookEtag;
      expect(deviceAEtag, isNotNull);

      // 2. Device A advances locally to Page 55 (1 second later).
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      await PdfPersistenceCoordinator.instance.flushAll();
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);

      // 3. Device B updates remote DB within 2 seconds (< 5s!) with a DIFFERENT ETag.
      final remoteDbKey = 'anx/database$currentDbVersion.db';
      final existingBytes = fakeClient.rawFileBytes(remoteDbKey)!;
      fakeClient.seedRemoteDb(
        remoteDbKey,
        existingBytes,
        mTime: DateTime.now().add(const Duration(seconds: 1)),
        eTag: '"device-b-etag"',
      );

      // 4. Device A triggers background SyncDirection.both AND auto upload:
      //    BOTH must invoke conflict confirmation instead of auto-overwriting B.
      int conflictPrompts = 0;
      syncNotifier.testDirectionConflictHandler = (_, __) async {
        conflictPrompts++;
        return null; // User cancels / postpones resolution
      };

      await syncNotifier.syncData(
        SyncDirection.both,
        null,
        trigger: SyncTrigger.auto,
      );
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );

      expect(conflictPrompts, 2);
      // Still only the initial Round 1 upload; Device B's snapshot was NOT overwritten.
      expect(fakeClient.uploadedDbPositions.length, 1);
      expect(fakeClient.currentEtag(remoteDbKey), '"device-b-etag"');
    });

    test(
        'real Sync.syncData: manual download on empty remote with non-empty local library produces zero uploads',
        () async {
      await seedBookInLocalDb(
        title: 'Local Non-Empty Library',
        lastReadPosition: PdfLocator.encodePageCfi(12),
      );

      int abortedPrompts = 0;
      syncNotifier.testSyncAbortedHandler = () async {
        abortedPrompts++;
      };

      await syncNotifier.syncData(
        SyncDirection.download,
        null,
        trigger: SyncTrigger.manual,
      );
      await syncNotifier.waitUntilSyncQueueIdleForTesting();

      expect(abortedPrompts, 1);
      expect(fakeClient.uploadedDbPositions, isEmpty);
      expect(fakeClient.uploadedAllPaths, isEmpty);
    });

    test(
        'real Sync.syncData: remote changing AFTER direction check triggers 412 If-Match, skips pre-delete, keeps remote snapshot and local pending progress',
        () async {
      final book = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(10),
      );

      // 1. Round 1 upload establishes confirmed remote ETag.
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );
      expect(fakeClient.uploadedDbPositions, [PdfLocator.encodePageCfi(10)]);
      final remoteDbKey = 'anx/database$currentDbVersion.db';
      final round1Etag = Prefs().lastUploadBookEtag!;

      // Build a distinct Device B snapshot (Page 88) to inject mid-flight.
      book.lastReadPosition = PdfLocator.encodePageCfi(88);
      await bookDao.updateBook(book);
      final deviceBSnapshotPath = await DBHelper.prepareUploadSnapshot();
      final deviceBBytes = await File(deviceBSnapshotPath).readAsBytes();
      await File(deviceBSnapshotPath).delete();

      // 2. Device A advances locally to Page 55 via PdfPersistenceCoordinator.
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      await PdfPersistenceCoordinator.instance.flushAll();
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);

      // 3. Intercept right before DB PUT (AFTER determineSyncDirection already
      //    confirmed round1Etag) and let Device B write Page 88 with a new ETag!
      fakeClient.onBeforeDbPut = () {
        fakeClient.seedRemoteDb(
          remoteDbKey,
          deviceBBytes,
          mTime: DateTime.now(),
          eTag: '"device-b-midflight-etag"',
        );
      };

      int conflictPrompts = 0;
      syncNotifier.testDirectionConflictHandler = (_, remoteDb) async {
        conflictPrompts++;
        expect(remoteDb.eTag, '"device-b-midflight-etag"');
        return null; // User postpones resolution
      };

      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );

      // Conditional PUT used If-Match: round1Etag with NO pre-delete, hit 412!
      expect(fakeClient.removedPaths, isEmpty);
      expect(fakeClient.lastDbPutIfMatch, round1Etag);
      expect(fakeClient.lastDbPutReplace, isFalse);
      expect(conflictPrompts, 1);

      // Device B's remote snapshot (Page 88) is still intact, and Device A's
      // local pending progress is still preserved for later conflict resolution.
      expect(fakeClient.currentEtag(remoteDbKey), '"device-b-midflight-etag"');
      expect(
        await fakeClient.readBookPositionFromRemoteDb(remoteDbKey),
        PdfLocator.encodePageCfi(88),
      );
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);
    });

    for (final duringDownload in [false, true]) {
      test(
          'real Sync.syncData: switch account during ${duringDownload ? 'GET' : '412 confirmation'} keeps both libraries and tracking intact',
          () async {
        fakeClient = _InMemorySyncClient(tempDir: tempRoot, config: const {
          'url': 'https://saved.invalid/dav',
          'username': 'saved',
        });
        Prefs().setSyncInfo(SyncProtocol.webdav, fakeClient.config);
        SyncClientFactory.setClientForTesting(fakeClient);
        final book = await seedBookInLocalDb(title: 'Server A');
        final snapshot = File(await DBHelper.prepareUploadSnapshot());
        final bytes = await snapshot.readAsBytes();
        await snapshot.delete();
        book.title = 'Local';
        await bookDao.updateBook(book);
        const key = 'anx/database$currentDbVersion.db';
        fakeClient.seedRemoteDb(key, bytes, eTag: '"before"');
        final other = _InMemorySyncClient(tempDir: tempRoot, config: const {
          'url': 'https://other.invalid/dav',
          'username': 'other',
        });
        other.seedRemoteDb(key, bytes, eTag: '"after"');
        var switched = false;
        void switchAccount() {
          Prefs().setSyncInfo(SyncProtocol.webdav, other.config);
          SyncClientFactory.setClientForTesting(other);
          switched = true;
        }

        if (duringDownload) {
          fakeClient.onAfterDbDownload = switchAccount;
        } else {
          fakeClient.onBeforeDbPut =
              () => fakeClient.seedRemoteDb(key, bytes, eTag: '"after"');
          syncNotifier.testDirectionConflictHandler = (_, __) async {
            switchAccount();
            return SyncDirection.upload;
          };
        }
        await syncNotifier.syncData(
          duringDownload ? SyncDirection.download : SyncDirection.upload,
          null,
          trigger: SyncTrigger.manual,
        );
        await syncNotifier.waitUntilSyncQueueIdleForTesting();
        expect(switched, isTrue);
        expect((await bookDao.selectBookById(book.id)).title, 'Local');
        expect(other.uploadedAllPaths, isEmpty);
        expect(other.dbDownloadCount, 0);
        expect(other.currentEtag(key), '"after"');
        expect(Prefs().lastUploadBookEtag, isNull);
        expect(Prefs().lastUploadBookDate, isNull);
        expect(container.read(syncProvider).isSyncing, isFalse);
      });
    }

    test(
        'real Sync.syncData: readProps 503 error aborts cleanly with zero deletes/uploads and preserves pending local progress',
        () async {
      final book = await seedBookInLocalDb(
        lastReadPosition: PdfLocator.encodePageCfi(10),
      );
      PdfPersistenceCoordinator.instance.recordPendingProgress(
        PendingPdfProgress(
          book: book,
          pageNumber: 55,
          lastReadPosition: PdfLocator.encodePageCfi(55),
          readingPercentage: 0.55,
          updateTime: DateTime.now(),
        ),
      );
      await PdfPersistenceCoordinator.instance.flushAll();
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);

      // Simulate transient WebDAV 503 on readProps (NOT 404!).
      fakeClient.readPropsError = DioException(
        requestOptions:
            RequestOptions(path: 'anx/database$currentDbVersion.db'),
        response: Response(
          requestOptions:
              RequestOptions(path: 'anx/database$currentDbVersion.db'),
          statusCode: 503,
          statusMessage: 'Service Unavailable',
        ),
        type: DioExceptionType.badResponse,
      );

      await syncNotifier.syncData(
        SyncDirection.both,
        null,
        trigger: SyncTrigger.auto,
      );
      await syncNotifier.syncData(
        SyncDirection.upload,
        null,
        trigger: SyncTrigger.auto,
      );

      expect(fakeClient.removedPaths, isEmpty);
      expect(fakeClient.uploadedDbPositions, isEmpty);
      expect(fakeClient.uploadedAllPaths, isEmpty);
      expect(
          PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit, isTrue);
    });

    test(
        'fresh install DBHelper.initDB succeeds even before file/cover dirs or documentPath exist',
        () async {
      await DBHelper.close();
      final freshRoot = await Directory.systemTemp.createTemp('anx_fresh_db_');
      final prevDocs = testDocumentsPathOverride;
      final prevCache = testCacheDirOverride;
      final prevDocPath = documentPath;
      try {
        testDocumentsPathOverride = freshRoot.path;
        testCacheDirOverride = Directory(p.join(freshRoot.path, 'cache'));
        // Deliberately simulate fresh install before file/ and cover/ exist
        // and with uninitialized documentPath.
        documentPath = '';

        final db = await DBHelper().initDB();
        final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        );
        final names = tables.map((row) => row['name']).toSet();
        expect(names, containsAll(['tb_books', 'tb_notes', 'tb_groups']));

        // Also verify awaitable initBasePath creates required subdirectories.
        await initBasePath();
        expect(documentPath, freshRoot.path);
        expect(getFileDir().existsSync(), isTrue);
        expect(getCoverDir().existsSync(), isTrue);
      } finally {
        await DBHelper.close();
        testDocumentsPathOverride = prevDocs;
        testCacheDirOverride = prevCache;
        documentPath = prevDocPath;
        await freshRoot.delete(recursive: true);
      }
    });
  });

  group('Scanned PDF region anchors & PdfAnnotationManager region hit-test',
      () {
    test('encodes, decodes, validates, and sorts pdf-rect:v1 region anchors',
        () {
      final encoded = PdfLocator.encodeRegionAnchor(
        pageNumber: 7,
        left: 0.1234,
        top: 0.25,
        right: 0.8765,
        bottom: 0.625,
      );
      expect(encoded, 'pdf-rect:v1:p=7&r=0.1234,0.2500,0.8765,0.6250');
      expect(PdfLocator.isPdfSpecificLocation(encoded), isTrue);
      expect(PdfLocator.extractPageNumber(encoded), 7);

      final decoded = PdfLocator.decodeRegionAnchor(encoded, maxPage: 20);
      expect(decoded, isNotNull);
      expect(decoded!.pageNumber, 7);
      expect(decoded.left, closeTo(0.1234, 0.0005));
      expect(decoded.top, closeTo(0.25, 0.0005));
      expect(decoded.right, closeTo(0.8765, 0.0005));
      expect(decoded.bottom, closeTo(0.625, 0.0005));

      expect(PdfLocator.decodeRegionAnchor(encoded, maxPage: 5), isNull);
      expect(
        PdfLocator.decodeRegionAnchor('pdf-rect:v1:p=7&r=0.8,0.2,0.1,0.5'),
        isNull,
      );

      final upper = PdfLocator.encodeRegionAnchor(
        pageNumber: 7,
        left: 0.1,
        top: 0.1,
        right: 0.5,
        bottom: 0.2,
      );
      final lower = PdfLocator.encodeRegionAnchor(
        pageNumber: 7,
        left: 0.1,
        top: 0.5,
        right: 0.5,
        bottom: 0.6,
      );
      expect(PdfLocator.compareReadingOrder(upper, lower), lessThan(0));
    });

    test(
        'hits, updates, and deletes scanned-PDF region notes without text layer',
        () {
      final manager = PdfAnnotationManager();
      addTearDown(manager.dispose);

      final cfi = PdfLocator.encodeRegionAnchor(
        pageNumber: 3,
        left: 0.2,
        top: 0.3,
        right: 0.8,
        bottom: 0.5,
      );
      final note = BookNote(
        id: 101,
        bookId: 1,
        content: 'Scanned diagram',
        cfi: cfi,
        chapter: 'Page 3',
        type: 'highlight',
        color: 'FFD700',
        readerNote: 'Key formula',
        updateTime: DateTime(2026, 1, 1),
      );
      manager.upsertNote(note);

      // Hit inside normalized bounds succeeds with no PdfDocument / no text layer.
      final hit = manager.hitTest(
        3,
        const PdfPoint(0, 0),
        normalizedPagePoint: const Offset(0.5, 0.4),
      );
      expect(hit, isNotNull);
      expect(hit!.note.id, 101);
      expect(hit.note.color, 'FFD700');

      // Miss outside bounds returns null.
      final miss = manager.hitTest(
        3,
        const PdfPoint(0, 0),
        normalizedPagePoint: const Offset(0.05, 0.05),
      );
      expect(miss, isNull);

      // Delete removes hit target immediately.
      manager.removeNoteById(101);
      expect(
        manager.hitTest(
          3,
          const PdfPoint(0, 0),
          normalizedPagePoint: const Offset(0.5, 0.4),
        ),
        isNull,
      );
    });
  });

  group('PdfContextMenuPlacement anchoring beside text selection', () {
    test('places toolbar directly above mid-screen selection (never top-stuck)',
        () {
      final placement = PdfContextMenuPlacement.resolve(
        selectionTopCenter: const Offset(200, 420),
        selectionBottomY: 444,
        viewportSize: const Size(412, 915),
        topSafeInset: 32,
        bottomSafeInset: 24,
      );

      expect(placement.placedAbove, isTrue);
      expect(placement.top, isNull);
      expect(placement.bottom, isNotNull);
      // Bottom offset anchors menu 14px above y=420 (i.e. bottom ≈ 915 - 420 + 14 = 509).
      expect(placement.bottom!, closeTo(509.0, 1.0));
      expect(placement.left, closeTo(200 - placement.maxWidth / 2, 1.0));
    });

    test('flips cleanly below selection when text is near top of viewport', () {
      final placement = PdfContextMenuPlacement.resolve(
        selectionTopCenter: const Offset(180, 68),
        selectionBottomY: 92,
        viewportSize: const Size(412, 915),
        topSafeInset: 36,
        bottomSafeInset: 24,
      );

      expect(placement.placedAbove, isFalse);
      expect(placement.bottom, isNull);
      expect(placement.top, isNotNull);
      // Placed below y=92 with handle clearance (+28px).
      expect(placement.top!, closeTo(120.0, 1.0));
    });

    test(
        'clamps horizontally inside viewport edges and respects keyboard inset',
        () {
      final leftEdge = PdfContextMenuPlacement.resolve(
        selectionTopCenter: const Offset(10, 400),
        selectionBottomY: 420,
        viewportSize: const Size(400, 800),
      );
      expect(leftEdge.left, greaterThanOrEqualTo(12.0));

      final rightEdge = PdfContextMenuPlacement.resolve(
        selectionTopCenter: const Offset(395, 400),
        selectionBottomY: 420,
        viewportSize: const Size(400, 800),
      );
      expect(rightEdge.left + rightEdge.maxWidth, lessThanOrEqualTo(388.0));

      final withKeyboard = PdfContextMenuPlacement.resolve(
        selectionTopCenter: const Offset(200, 720),
        selectionBottomY: 744,
        viewportSize: const Size(400, 800),
        keyboardInset: 320,
      );
      expect(withKeyboard.placedAbove, isTrue);
      expect(withKeyboard.bottom!, greaterThanOrEqualTo(332.0));
    });
  });

  group('Multimodal Vision AI message parsing', () {
    test('extracts display text without leaking base64 image payloads', () {
      final pngSample = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
      ]);
      final encoded = base64Encode(pngSample);
      final msg = ChatMessage.human(
        ChatMessageContent.multiModal([
          ChatMessageContent.text('Explain this circuit diagram.'),
          ChatMessageContent.image(data: encoded, mimeType: 'image/png'),
        ]),
      );

      final display = chatMessageDisplayContent(msg);
      expect(display, 'Explain this circuit diagram.');
      expect(display, isNot(contains(encoded)));

      final decodedImages = extractChatMessageImageBytes(msg);
      expect(decodedImages.length, 1);
      expect(decodedImages.first, equals(pngSample));

      final imageOnlyMsg = ChatMessage.human(
        ChatMessageContent.image(data: encoded, mimeType: 'image/png'),
      );
      expect(chatMessageDisplayContent(imageOnlyMsg), isEmpty);
      expect(extractChatMessageImageBytes(imageOnlyMsg).length, 1);
    });
  });

  group('PdfReflowFormatter two-column edge cases', () {
    test('detects short 2-line-per-column layout and does not false-split TOC',
        () {
      const shortTwoCol = [
        PdfReflowFragment(
          text: 'LEFT_COL_FIRST_LINE',
          left: 60,
          right: 220,
          top: 734,
          bottom: 720,
        ),
        PdfReflowFragment(
          text: 'LEFT_COL_SECOND_LINE',
          left: 60,
          right: 230,
          top: 708,
          bottom: 694,
        ),
        PdfReflowFragment(
          text: 'RIGHT_COL_FIRST_LINE',
          left: 340,
          right: 510,
          top: 734,
          bottom: 720,
        ),
        PdfReflowFragment(
          text: 'RIGHT_COL_SECOND_LINE',
          left: 340,
          right: 520,
          top: 708,
          bottom: 694,
        ),
      ];
      final reflowed = PdfReflowFormatter.formatStructuredFragments(
        shortTwoCol,
        pageWidth: 600,
      ).join('\n');
      expect(
        reflowed.indexOf('LEFT_COL_SECOND_LINE'),
        lessThan(reflowed.indexOf('RIGHT_COL_FIRST_LINE')),
      );

      // Single-column TOC with narrow right-aligned page numbers must NOT split.
      const singleColToc = [
        PdfReflowFragment(
          text: 'Chapter 1 Introduction',
          left: 60,
          right: 240,
          top: 734,
          bottom: 720,
        ),
        PdfReflowFragment(
          text: '12',
          left: 520,
          right: 536,
          top: 734,
          bottom: 720,
        ),
        PdfReflowFragment(
          text: 'Chapter 2 Methods',
          left: 60,
          right: 220,
          top: 708,
          bottom: 694,
        ),
        PdfReflowFragment(
          text: '24',
          left: 520,
          right: 536,
          top: 708,
          bottom: 694,
        ),
      ];
      expect(
        PdfReflowFormatter.detectTwoColumnSplit(singleColToc, pageWidth: 600),
        isNull,
      );
    });
  });

  group('AiHistoryStore externalized images & PdfRegionThumbnailService cache',
      () {
    test(
        'externalizes PNG screenshots to JPEG cache, hydrates cleanly, and prunes orphans',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();

      final tempCache =
          await Directory.systemTemp.createTemp('anx_ai_hist_img_');
      final prevDocs = testDocumentsPathOverride;
      testDocumentsPathOverride = p.join(tempCache.path, 'docs');
      final prevCache = testCacheDirOverride;
      testCacheDirOverride = tempCache;
      try {
        final rawImg = img.Image(width: 240, height: 140);
        img.fill(rawImg, color: img.ColorRgb8(40, 120, 210));
        final pngBytes = Uint8List.fromList(img.encodePng(rawImg));
        final pngB64 = base64Encode(pngBytes);

        final entry = AiChatHistoryEntry(
          id: 'session-vision-1',
          serviceId: 'openai',
          model: 'gpt-4o',
          createdAt: 1000,
          updatedAt: 2000,
          completed: true,
          messages: [
            ChatMessage.human(
              ChatMessageContent.multiModal([
                ChatMessageContent.text('Analyze chart'),
                ChatMessageContent.image(data: pngB64, mimeType: 'image/png'),
              ]),
            ),
            ChatMessage.ai('This is a blue rectangle.'),
          ],
        );

        await AiHistoryStore.upsertEntry(entry);

        // ai_history.json stores compact anx-img-cache:// reference, NOT base64.
        final jsonFile = File(
            p.join(testDocumentsPathOverride!, AiHistoryStore.historyFileName));
        final jsonText = await jsonFile.readAsString();
        expect(jsonText, contains(AiHistoryStore.imageCacheScheme));
        expect(jsonText, isNot(contains(pngB64)));

        final imgDir = Directory(p.join(
            testDocumentsPathOverride!, AiHistoryStore.imageCacheDirName));
        final cachedFiles = imgDir.listSync().whereType<File>().toList();
        expect(cachedFiles.length, 1);
        expect(cachedFiles.first.path, endsWith('.jpg'));

        // Reading history stays lightweight while recognizing image presence.
        final stored = await AiHistoryStore.readHistory();
        expect(stored.length, 1);
        expect(hasChatMessageImages(stored.first.messages.first), isTrue);
        expect(
          chatMessageDisplayContent(stored.first.messages.first),
          'Analyze chart',
        );

        // Hydrating restores valid JPEG bytes into base64 for rendering / AI turns.
        final hydrated = await AiHistoryStore.hydrateEntry(stored.first);
        final hydratedImages =
            extractChatMessageImageBytes(hydrated.messages.first);
        expect(hydratedImages.length, 1);
        expect(hydratedImages.first[0], 0xFF);
        expect(hydratedImages.first[1], 0xD8);

        // Removing the history entry prunes the orphaned cached image file.
        await AiHistoryStore.removeEntry('session-vision-1');
        expect(imgDir.listSync().whereType<File>().toList(), isEmpty);
      } finally {
        testDocumentsPathOverride = prevDocs;
        testCacheDirOverride = prevCache;
        await tempCache.delete(recursive: true);
      }
    });

    test('PdfRegionThumbnailService caches deterministic JPEG thumbnails',
        () async {
      final tempCache =
          await Directory.systemTemp.createTemp('anx_region_thumb_');
      final prevCache = testCacheDirOverride;
      testCacheDirOverride = tempCache;
      try {
        const region = PdfRegionAnchor(
          pageNumber: 3,
          left: 0.15,
          top: 0.2,
          right: 0.85,
          bottom: 0.6,
        );
        expect(
          PdfRegionThumbnailService.cacheFileNameFor(42, region),
          'b42_p3_1500_2000_8500_6000.jpg',
        );
        expect(
          await PdfRegionThumbnailService.getCachedThumbnail(
            bookId: 42,
            region: region,
          ),
          isNull,
        );

        final sample = img.Image(width: 900, height: 500);
        img.fill(sample, color: img.ColorRgb8(200, 80, 60));
        final png = Uint8List.fromList(img.encodePng(sample));

        final cached =
            await PdfRegionThumbnailService.cacheThumbnailFromImageBytes(
          bookId: 42,
          region: region,
          imageBytes: png,
        );
        expect(cached, isNotNull);
        expect(cached!.existsSync(), isTrue);

        final bytes = await cached.readAsBytes();
        expect(bytes[0], 0xFF);
        expect(bytes[1], 0xD8);
        final decoded = img.decodeImage(bytes);
        expect(decoded, isNotNull);
        expect(decoded!.width, lessThanOrEqualTo(640));

        final hit = await PdfRegionThumbnailService.getCachedThumbnail(
          bookId: 42,
          region: region,
        );
        expect(hit?.path, cached.path);
      } finally {
        testCacheDirOverride = prevCache;
        await tempCache.delete(recursive: true);
      }
    });
  });
}

class _InMemorySyncClient extends SyncClientBase {
  _InMemorySyncClient({required this.tempDir, this.config = const {}});

  final Directory tempDir;
  final Map<String, Uint8List> _files = {};
  final Map<String, DateTime> _mTimes = {};
  final Map<String, String?> _eTags = {};
  final List<String> uploadedDbPositions = [];
  final List<String> uploadedAllPaths = [];
  final List<String> removedPaths = [];
  int dbDownloadCount = 0;
  int _etagCounter = 0;

  String? lastDbPutIfMatch;
  bool? lastDbPutIfNoneMatchAny;
  bool? lastDbPutReplace;
  void Function()? onBeforeDbPut;
  Future<void> Function(String path)? onSafeReadDir;
  void Function()? onAfterDbDownload;
  bool omitEtagInTransferResponse = false;
  Object? readPropsError;

  Completer<void>? _pauseDbUploadStarted;
  Completer<void>? _pauseDbUploadRelease;
  Completer<void>? _pauseFileDownloadStarted;
  Completer<void>? _pauseFileDownloadRelease;

  Uint8List? rawFileBytes(String remotePath) => _files[_norm(remotePath)];
  String? currentEtag(String remotePath) => _eTags[_norm(remotePath)];

  Future<String?> readBookPositionFromRemoteDb(String remotePath) async {
    final bytes = _files[_norm(remotePath)];
    if (bytes == null) return null;
    final inspectPath = p.join(
      tempDir.path,
      'cache',
      'inspect_remote_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    await File(inspectPath).writeAsBytes(bytes, flush: true);
    final db = await databaseFactoryFfi.openDatabase(
      inspectPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final rows = await db.query('tb_books', columns: ['last_read_position']);
      if (rows.isEmpty) return null;
      return rows.first['last_read_position'] as String?;
    } finally {
      await db.close();
      await File(inspectPath).delete();
    }
  }

  void pauseFirstDbUpload({
    required Completer<void> started,
    required Completer<void> release,
  }) {
    _pauseDbUploadStarted = started;
    _pauseDbUploadRelease = release;
  }

  void pauseNextFileDownload({
    required Completer<void> started,
    required Completer<void> release,
  }) {
    _pauseFileDownloadStarted = started;
    _pauseFileDownloadRelease = release;
  }

  void seedRemoteDb(
    String remotePath,
    Uint8List bytes, {
    DateTime? mTime,
    String? eTag,
  }) {
    final key = _norm(remotePath);
    _files[key] = bytes;
    _mTimes[key] = mTime ?? DateTime.now();
    _eTags[key] = eTag ?? '"etag-${++_etagCounter}"';
  }

  void seedRemoteFile(String remotePath, Uint8List bytes) {
    final key = _norm(remotePath);
    _files[key] = bytes;
    _mTimes[key] = DateTime.now();
    _eTags[key] = '"etag-${++_etagCounter}"';
  }

  String _norm(String path) => path.startsWith('/') ? path.substring(1) : path;

  @override
  Future<void> ping() async {}

  @override
  Future<void> testFullCapabilities() async {}

  @override
  Future<void> mkdirAll(String path) async {}

  @override
  Future<bool> isExist(String path) async => true;

  @override
  Future<List<RemoteFile>> readDir(String path) async {
    final prefix = _norm(path);
    final dirPrefix = prefix.endsWith('/') ? prefix : '$prefix/';
    final result = <RemoteFile>[];
    for (final entry in _files.entries) {
      if (!entry.key.startsWith(dirPrefix)) continue;
      final rest = entry.key.substring(dirPrefix.length);
      if (rest.isEmpty || rest.contains('/')) continue;
      result.add(
        RemoteFile(
          path: entry.key,
          name: rest,
          isDir: false,
          size: entry.value.length,
          eTag: _eTags[entry.key],
          mTime: _mTimes[entry.key],
        ),
      );
    }
    return result;
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    if (onSafeReadDir != null) {
      await onSafeReadDir!(path);
    }
    return readDir(path);
  }

  @override
  Future<RemoteFile?> readProps(String path) async {
    if (readPropsError != null) {
      throw readPropsError!;
    }
    final key = _norm(path);
    final bytes = _files[key];
    if (bytes == null) return null;
    return RemoteFile(
      path: key,
      name: p.basename(key),
      isDir: false,
      size: bytes.length,
      eTag: _eTags[key],
      mTime: _mTimes[key],
    );
  }

  @override
  Future<void> remove(String path) async {
    final key = _norm(path);
    removedPaths.add(key);
    _files.remove(key);
    _mTimes.remove(key);
    _eTags.remove(key);
  }

  @override
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final key = _norm(remotePath);
    final bytes = await File(localPath).readAsBytes();
    onProgress?.call(0, bytes.length);

    if (key.endsWith('.db')) {
      lastDbPutIfMatch = ifMatchEtag;
      lastDbPutIfNoneMatchAny = ifNoneMatchAny;
      lastDbPutReplace = replace;

      final beforeHook = onBeforeDbPut;
      if (beforeHook != null) {
        onBeforeDbPut = null;
        beforeHook();
      }

      if (_pauseDbUploadStarted != null) {
        final started = _pauseDbUploadStarted!;
        final release = _pauseDbUploadRelease!;
        _pauseDbUploadStarted = null;
        _pauseDbUploadRelease = null;
        if (!started.isCompleted) started.complete();
        await release.future;
      }

      // Enforce WebDAV conditional PUT semantics (If-None-Match: * / If-Match).
      if (ifNoneMatchAny && _files.containsKey(key)) {
        throw SyncPreconditionFailedException(key, 'If-None-Match: * failed');
      }
      if (ifMatchEtag != null && ifMatchEtag.trim().isNotEmpty) {
        final current = _eTags[key]?.trim();
        if (current != ifMatchEtag.trim()) {
          throw SyncPreconditionFailedException(
            key,
            'If-Match failed: expected=$ifMatchEtag actual=$current',
          );
        }
      }
    } else if (replace && !ifNoneMatchAny && ifMatchEtag == null) {
      if (_files.containsKey(key)) {
        removedPaths.add(key);
      }
    }

    _files[key] = bytes;
    _mTimes[key] = DateTime.now();
    _eTags[key] = '"etag-${++_etagCounter}"';
    uploadedAllPaths.add(key);

    if (key.endsWith('.db')) {
      final inspectPath = p.join(
        tempDir.path,
        'cache',
        'inspect_${DateTime.now().microsecondsSinceEpoch}.db',
      );
      await File(inspectPath).writeAsBytes(bytes, flush: true);
      final db = await databaseFactoryFfi.openDatabase(
        inspectPath,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        final rows =
            await db.query('tb_books', columns: ['last_read_position']);
        if (rows.isNotEmpty) {
          uploadedDbPositions.add(rows.first['last_read_position'] as String);
        }
      } finally {
        await db.close();
        await File(inspectPath).delete();
      }
    }

    onProgress?.call(bytes.length, bytes.length);
    return RemoteTransferMetadata(
      eTag: omitEtagInTransferResponse ? null : _eTags[key],
      mTime: _mTimes[key],
    );
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final key = _norm(remotePath);
    final bytes = _files[key];
    if (bytes == null) {
      throw StateError('Remote file not found: $key');
    }
    final transferredEtag = _eTags[key];
    final transferredMTime = _mTimes[key];

    onProgress?.call(0, bytes.length);

    if (!key.endsWith('.db') && _pauseFileDownloadStarted != null) {
      final started = _pauseFileDownloadStarted!;
      final release = _pauseFileDownloadRelease!;
      _pauseFileDownloadStarted = null;
      _pauseFileDownloadRelease = null;
      if (!started.isCompleted) started.complete();
      await release.future;
    }

    final file = File(localPath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);

    if (key.endsWith('.db')) {
      dbDownloadCount++;
      final afterHook = onAfterDbDownload;
      if (afterHook != null) {
        onAfterDbDownload = null;
        afterHook();
      }
    }
    onProgress?.call(bytes.length, bytes.length);
    return RemoteTransferMetadata(
      eTag: omitEtagInTransferResponse ? null : transferredEtag,
      mTime: transferredMTime,
    );
  }

  @override
  String get protocolName => 'FakeSync';

  @override
  final Map<String, dynamic> config;

  @override
  void updateConfig(Map<String, dynamic> newConfig) {}

  @override
  bool get isConfigured => true;
}
