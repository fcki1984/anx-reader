import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/interactive_reply.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_sync_core/web_citation_limits.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fixtures/embedding_bench/sample_book.dart';

class _History implements CloudSyncClient {
  _History(this.entry);
  final AiChatHistoryEntry entry;
  final writes = <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>> getAiHistory() async => {
        'revision': 7,
        'conversations': [entry.toJson()]
      };
  @override
  Future<void> putAiHistory(Map<String, dynamic> bundle) async {
    writes.add(bundle);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> snapshot(String md5, int n, String text) {
  final digest = sha256.convert(utf8.encode(text)).toString();
  return {
    'source': {'fingerprint': md5, 'title': '同名书'},
    'number': n,
    'chapter': '原书章节',
    'locator': 'anx-web:$digest',
    'start': 0,
    'end': text.length,
    'snapshot': text,
    'digest': digest
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Book a, b;
  late File edition;
  late AiChatHistoryEntry history;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('native-web-citation-');
    testDocumentsPathOverride = dir.path;
    testCacheDirOverride = dir;
    await Directory('${dir.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    Future<Book> add(String path, double progress) async {
      final file = File('${dir.path}/$path');
      final id = await bookDao.save(Book.mock().copyWith(
          id: -1,
          title: '同名书',
          filePath: path,
          md5: md5.convert(await file.readAsBytes()).toString(),
          lastReadPosition: 'initial-$path',
          readingPercentage: progress));
      return bookDao.selectBookById(id);
    }

    writeEpub('${dir.path}/a.epub', '<p>同名异版也有这句话：远处传来一阵汽笛声。</p>');
    a = await add('a.epub', .65);
    edition = File('${dir.path}/b.epub');
    final fixture = Platform.environment['ANX_CITATION_FIXTURE'];
    if (fixture != null) {
      await File('$fixture/edition.epub').copy(edition.path);
      history = AiChatHistoryEntry.fromSyncJson(
          jsonDecode(await File('$fixture/answer.json').readAsString()));
    } else {
      writeEpub(edition.path, '<h1>原书章节</h1><p>岸边的树叶。远处传来一阵汽笛声。风吹动水面。</p>');
      final digest = md5.convert(await edition.readAsBytes()).toString();
      history = AiChatHistoryEntry.fromSyncJson({
        'id': 'chat',
        'createdAt': 1,
        'updatedAt': 2,
        'completed': true,
        'messages': [
          {
            'type': 'human',
            'content': {'type': 'text', 'content': '查证'}
          },
          {'type': 'ai', 'content': '引用 [159] [160] [161] [162]'}
        ],
        'evidence': {
          '1': {
            'scope': 'whole',
            'citations': [
              for (var i = 1; i <= 161; i++) snapshot(digest, i, '批注$i'),
              snapshot(digest, 162, '…远处传来一阵汽笛声。…')
            ]
          }
        }
      });
    }
    b = await add('b.epub', .25);
  });
  tearDownAll(() async {
    await DBHelper.close();
    testCacheDirOverride = null;
    testDocumentsPathOverride = null;
    await dir.delete(recursive: true);
  });
  test(
      'native history retains [159] through [162] and the large Web allowance cannot be used for native or malformed evidence',
      () async {
    final entry = AiChatHistoryEntry.fromSyncJson(
        jsonDecode(jsonEncode(history.toJson())));
    final refs = entry.evidence[1]!.citations;
    expect(refs.length, 162);
    expect(refs.skip(158).map((c) => c.number), [159, 160, 161, 162]);
    expect(replyCitationNumbers(entry.messages[1].contentAsString),
        {159, 160, 161, 162});
    expect(refs.last.source!.fingerprint, b.md5);
    expect(refs.last.snapshot, contains('汽笛声'));
    final row = snapshot(b.md5!, 161, '汽笛声');
    expect(() => BookCitation.fromJson({...row, 'snapshot': '被替换'}),
        throwsFormatException);
    expect(
        () => BookCitation.fromJson(
            {...row, 'number': WebCitationLimits.count + 1}),
        throwsFormatException);
    expect(() => BookCitation.fromJson({...row}..remove('snapshot')),
        throwsFormatException);
    BookEvidence list(int count, String text) => BookEvidence.fromJson({
          'scope': 'whole',
          'citations': [
            for (var i = 1; i <= count; i++) snapshot(b.md5!, i, text)
          ]
        });
    expect(list(606, '行').citations.last.number, 606);
    expect(() => list(161, '字' * 8192), throwsFormatException);
    expect(() => list(1, '字' * 8193), throwsFormatException);
    expect(
        () => BookEvidence.fromJson({
              'scope': 'whole',
              'citations': [row, row]
            }),
        throwsFormatException);
    final citation = refs.last;
    expect(
        await BookIndex.instance.resolveExcerpt(a, b.md5!, citation.snapshot!),
        isNull);
    expect(
        await BookIndex.instance.resolveExcerpt(b, b.md5!, citation.snapshot!),
        isNotNull);
    stdout.writeln(
        'PASS ${Platform.environment['ANX_CITATION_FIXTURE'] == null ? 'local fixture' : 'real server bundle'}: [159]..[162] survive native decoding, [606] valid, wrong edition and oversized or invalid evidence rejected');
  });
  test('legacy caches recover a pin only for the same answer and service',
      () async {
    final meta = SyncMetaStore(dbPathOverride: '${dir.path}/selection.db');
    addTearDown(meta.close);
    final endpoint = '${'a' * 64}:openai';
    final doc = {
      ...history.toJson(),
      'serviceId': 'one',
      'model': 'same',
      'modelChoice': {
        'id': 'one',
        'model': 'same',
        'mode': 'explicit',
        'endpoint': endpoint,
      },
    };
    final remote = _History(AiChatHistoryEntry.fromSyncJson(doc));
    final legacy = Map<String, dynamic>.of(doc)..remove('modelChoice');
    for (final fields in <Map<String, dynamic>>[
      {},
      {'serviceId': 'another'},
      {
        'messages': [
          ...legacy['messages'],
          {
            'type': 'human',
            'content': {'type': 'text', 'content': 'new'}
          },
          {'type': 'ai', 'content': 'new answer'},
        ]
      },
    ]) {
      var local = AiChatHistoryEntry.fromSyncJson({...legacy, ...fields});
      final versions = local.messageVersions;
      await SyncOptionalModules.syncAiHistory(
        client: remote,
        metaStore: meta,
        localDeviceId: 'old-phone',
        localBookIdToKey: const {},
        bookKeyToLocalId: const {},
        readLocalHistory: () async => [local],
        replaceLocalHistory: (entries) async => local = entries.single,
      );
      expect(local.messageVersions, versions);
      expect(local.modelChoice?.endpoint, fields.isEmpty ? endpoint : null);
    }
  });

  test(
      'an old phone with a clipped copy recovers the rest on sync without duplicating the reply',
      () async {
    final meta = SyncMetaStore(dbPathOverride: '${dir.path}/sync.db');
    addTearDown(meta.close);
    final remote = _History(history);
    final original = history.evidence[1]!;
    var local = history.copyWith(evidence: {
      1: BookEvidence(
          scope: original.scope,
          citations: original.citations.take(160).toList())
    });
    for (var i = 0; i < 2; i++) {
      await SyncOptionalModules.syncAiHistory(
        client: remote,
        metaStore: meta,
        localDeviceId: 'old-phone',
        localBookIdToKey: const {},
        bookKeyToLocalId: const {},
        readLocalHistory: () async => [local],
        replaceLocalHistory: (entries) async => local = entries.single,
      );
      expect(local.messages, hasLength(2));
      expect(local.evidence[1]!.citations.last.number, 162);
    }
    expect(remote.writes, hasLength(1));
    expect(
        remote.writes.single['conversations'].single['evidence']['1']
            ['citations'],
        hasLength(162));
  });
  test(
      'excerpt matching handles Web whitespace, clipped ends and chunk boundaries but not ambiguity within or across passages',
      () {
    final store = PassageStore(':memory:');
    addTearDown(store.close);
    const key = '1:book';
    BookPassage row(String body, int i, {int spine = 2}) => BookPassage(
        text: body,
        chapter: '章节',
        locator: 'epubcfi(/6/$spine!/4/$i,/1:0,/1:${body.length})');
    final first = row('渡口  \n 笛声。日出。', 2);
    store.replace(key, [
      first,
      row('转身。日出。', 4),
      row('远处树影。重叠重叠。', 6),
      row('下一卷', 2, spine: 4)
    ]);
    expect(store.uniqueExcerpt(key, '…渡口 笛声。…')?.locator, first.locator);
    expect(store.uniqueExcerpt(key, '日出。 转身。')?.locator, first.locator);
    for (final text in ['日出。', '重叠', '重叠。 下一卷', '不存在', '…', '\x00']) {
      expect(store.uniqueExcerpt(key, text), isNull, reason: text);
    }
    final pdf = [
      ...splitPdfText('${'甲' * 598}海上日出', 1),
      ...splitPdfText('${'乙' * 597}新舟 已到', 2)
    ];
    store.replace('2:pdf', pdf);
    expect(store.uniqueExcerpt('2:pdf', '海上日出')?.locator, pdf.first.locator);
    expect(store.uniqueExcerpt('2:pdf', '新舟 已到')?.locator, pdf[2].locator);
    expect(store.uniqueExcerpt('2:pdf', '海上 日出'), isNull);
    expect(store.uniqueExcerpt('2:pdf', '日出 乙'), isNull);
  });
  testWidgets(
      'A to synced B: preview and back keep progress; missing, same-title replacement and later replacement never open the wrong book',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final openings = <({Book book, BookPassage passage})>[];
    container.read(currentReadingProvider.notifier).start(
        CurrentReadingState(
            book: a, cfi: a.lastReadPosition, percentage: a.readingPercentage),
        resumeCitation: (book, p) => openings.add((book: book, passage: p)));
    final locale = const Locale('en');
    final citation = history.evidence[1]!.citations.last;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            locale: locale,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
                body: BookEvidenceView(
                    evidence: history.evidence[1]!,
                    book: () async => a,
                    citedNumbers: const {162})))));
    await tester.pumpAndSettle();
    final t = L10n.of(tester.element(find.byType(BookEvidenceView)));
    final button = find.textContaining('[162]');
    Future<void> wait(bool Function() check) async {
      for (var i = 0; i < 100 && !check(); i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(check(), isTrue);
      await tester.pumpAndSettle();
    }

    Future<void> view({required bool available}) async {
      await tester.runAsync(() async {
        tester
            .widget<TextButton>(find.ancestor(
                of: button, matching: find.bySubtype<TextButton>()))
            .onPressed!();
      });
      await wait(() => find
          .text(available ? t.readerResumeHere : t.bookEvidenceMissing)
          .evaluate()
          .isNotEmpty);
      expect(find.text(citation.snapshot!), findsOneWidget);
      expect(find.text(t.readerResumeHere),
          available ? findsOneWidget : findsNothing);
    }

    Future<void> progress() async {
      expect(container.read(currentReadingProvider).cfi, a.lastReadPosition);
      await tester.runAsync(() async {
        for (final book in [a, b]) {
          final current = await bookDao.selectBookById(book.id);
          expect(current.lastReadPosition, book.lastReadPosition);
          expect(current.readingPercentage, book.readingPercentage);
        }
      });
    }

    final saved = edition.readAsBytesSync();
    addTearDown(() => edition.writeAsBytesSync(saved));
    edition.deleteSync();
    await view(available: false);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    edition.writeAsBytesSync(saved);
    await view(available: true);
    await tester.tap(find.text(t.readerSourcePreview));
    await wait(() =>
        find.byType(SourceChapter).evaluate().isNotEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(openings, isEmpty);
    await progress();
    // Replacing an already verified file invalidates the displayed button.
    edition.writeAsBytesSync(File(a.fileFullPath).readAsBytesSync());
    await tester.tap(find.text(t.readerResumeHere));
    await wait(() => find.byType(SnackBar).evaluate().isNotEmpty);
    expect(openings, isEmpty);
    await progress();
    edition.writeAsBytesSync(saved);
    await view(available: true);
    await tester.tap(find.text(t.readerResumeHere));
    await wait(() => openings.isNotEmpty);
    expect(openings.single.book.id, b.id);
    expect(openings.single.passage.locator, startsWith('epubcfi('));
    expect(openings.single.passage.text, contains('汽笛声'));
    await progress();
    stdout.writeln(
        'PASS [162] preview, chapter and back leave A and B progress untouched, missing/replaced B cannot open, downloaded original explicitly resumes at native CFI');
  });
}
