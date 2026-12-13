import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_discussion.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../integration_test/book_sources.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Android fixture uses real indexed EPUBs and restores the source',
      () async {
    final dir = Directory.systemTemp.createTempSync('anx-source-fixture-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() {
      documentPath = old;
      testCacheDirOverride = null;
      dir.deleteSync(recursive: true);
    });
    await verifyBookSources();
  });
  const first = BookPassage(
      text: 'Before the\nbridge   opened in summer.',
      chapter: 'June',
      locator: 'L1');
  const second = BookPassage(
      text: 'Under a different bridge.', chapter: 'May', locator: 'L2');

  test('comparison requires independently checked evidence for both marks', () {
    const pair = [first, second];
    const marks = ['the bridge opened', 'different bridge'];
    const old = {'id': 1, 'text': 'Earlier', 'quote': 'the bridge opened'};
    const current = {'id': 2, 'text': 'Now', 'quote': 'different bridge'};
    CheckedAnswer check(List<Object> claims) =>
        checkBookAnswer(jsonEncode({'claims': claims}), pair,
            selections: marks);
    expect(check([old, current]).status, EvidenceStatus.supported);
    expect(check([old]).status, EvidenceStatus.invalid);
    expect(check([old, old]).status, EvidenceStatus.invalid);
    expect(
        check([
          {...old, 'quote': 'in summer'},
          current
        ]).status,
        EvidenceStatus.invalid);
    expect(check([]).status, EvidenceStatus.insufficient);
    final prompt = bookQuestion('How?', pair, 'en', selections: marks);
    expect(prompt, contains('"selection":"different bridge"'));
  });

  test('previous reply is dropped if any source is missing or scope changes',
      () {
    final messages = [
      ChatMessage.humanText('Which?'),
      ChatMessage.ai('Earlier [1] and later [2].')
    ];
    final evidence = {
      1: BookEvidence(scope: 'read', citations: [
        BookCitation.match(1, first, 'the bridge opened'),
        BookCitation.match(2, second, 'different bridge'),
      ])
    };
    String? reply(PassageScope scope, List<BookPassage> sources) =>
        verifiedPreviousReply(messages, evidence, scope, sources);
    expect(reply(PassageScope.read, [second, first]), 'Earlier and later.');
    expect(reply(PassageScope.read, [second]), isNull);
    expect(reply(PassageScope.whole, [first, second]), isNull);
    expect(
        reply(PassageScope.read, [
          first,
          const BookPassage(text: 'changed', locator: 'L2', chapter: 'May')
        ]),
        isNull);
  });

  test('chapter bias preserves new whole-book matches without duplicates', () {
    final all = List.generate(8,
        (i) => BookPassage(text: 'passage', locator: 'p$i', chapter: 'other'));
    final result = prioritizeChapter(all, [first, all.first, second]);
    expect(result, [first, ...all.take(7)]);
    expect(prioritizeChapter(all, []), all);
  });

  test(
      'citation offsets survive line wrapping, reject changed text and wrong anchors',
      () {
    final c = BookCitation.match(1, first, 'the bridge opened');
    expect(c.quote(first), 'the\nbridge   opened');
    expect(c.quote(second), isNull);
    expect(
        c.quote(const BookPassage(
            text: 'changed original passage', chapter: 'June', locator: 'L1')),
        isNull);
    expect(BookCitation.fromJson(c.toJson()).quote(first), c.quote(first));
  });

  test('fresh keyword matches rank first and prior hits are de-duplicated',
      () async {
    final calls = <String>[];
    final result =
        await discussionSources('When?', 'Which bridge?', (query) async {
      calls.add(query);
      return query == 'When?' ? [second] : [first, second];
    });
    expect(calls, ['When?', 'Which bridge?']);
    expect(result, [second, first]);
    expect(await discussionSources('When?', null, (_) async => []), isEmpty);
  });

  test(
      'two checked turns re-open after reindexing, without persisting retrieved paragraphs',
      () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    server.listen((req) async {
      requests.add(await utf8.decoder.bind(req).join());
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'status': 'completed',
        'output_text': jsonEncode({
          'claims': [
            {
              'text': requests.length == 1 ? 'First reply' : 'Follow-up reply',
              'id': 1,
              'quote': '红色信封藏在窗下'
            }
          ]
        })
      }));
      await req.response.close();
    });
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final target = AiProvider(
        id: 'local',
        title: 'Local',
        protocol: AiProtocol.responses,
        model: 'test',
        url: 'http://127.0.0.1:' + server.port.toString() + '/v1',
        apiKeys: const [AiApiKey(id: 'k', key: 'dummy')]);
    Prefs().saveAiProviders([target]);
    final dir = Directory.systemTemp.createTempSync('anx-discussion-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    testDocumentsPathOverride = dir.path;
    addTearDown(() {
      documentPath = old;
      testCacheDirOverride = null;
      testDocumentsPathOverride = null;
      dir.deleteSync(recursive: true);
    });
    final book =
        Book.mock().copyWith(id: 101, md5: 'abc', filePath: 'letter.epub');
    final zip = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><head><title>来信</title></head><body><p>红色信封藏在窗下，他没能看到。</p></body></html>'
    }.entries) {
      zip.addFile(ArchiveFile.string(item.key, item.value));
    }
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encode(zip));
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier);
    AiChatHistoryEntry? entry;
    for (final q in ['红色信封', '他呢']) {
      final earlier = entry == null
          ? null
          : previousBookQuestion(
              entry.messages, entry.evidence, PassageScope.whole);
      final passages = await BookDiscussion.search(
          book, PassageScope.whole, null, q, earlier,
          keywords: true);
      expect(passages, hasLength(1));
      final turn = BookDiscussion(
          question: q,
          scope: PassageScope.whole,
          sources: passages,
          target: target,
          previous: earlier);
      final response = await turn.answer('zh', CancelableLangchainRunner());
      expect(response.status, EvidenceStatus.supported);
      entry = await chat.saveBookAnswer(book, turn, response,
          newTopic: entry == null);
      expect(entry, isNotNull);
      chat.loadHistoryEntry(entry!);
    }
    expect(requests, hasLength(2));
    expect(requests.last, contains('红色信封'));
    expect(requests.last, isNot(contains('First reply')));
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.messages, hasLength(4));
    expect(saved.evidence.keys, [1, 3]);
    expect(jsonEncode(saved.toJson()), isNot(contains('藏在窗下')));
    expect(
        previousBookQuestion(saved.messages, saved.evidence, PassageScope.read),
        isNull);
    expect(
        previousBookQuestion(
            saved.messages, saved.evidence, PassageScope.whole),
        '他呢');
    await BookIndex.instance.remove(book.id);
    for (final e in saved.evidence.values) {
      final c = e.citations.single;
      expect(c.number, 1);
      final p = await BookIndex.instance.resolve(book, c.locator, c.digest);
      expect(c.quote(p!), '红色信封藏在窗下');
    }
    expect(requests, hasLength(2));
    await AiHistoryStore.upsertEntry(saved.copyWith(messages: [
      ...saved.messages.take(3),
      ChatMessage.ai('Replacement without evidence')
    ], evidence: const {}));
    expect((await AiHistoryStore.readHistory()).single.evidence.keys, [1]);
  });
}
