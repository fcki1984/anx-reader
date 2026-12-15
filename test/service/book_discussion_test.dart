import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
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

  test('legacy discussions retain verified excerpts after rebuilding the index',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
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
    final passage = (await BookIndex.instance.search(book, '红色信封')).single;
    final entry = AiChatHistoryEntry(
      id: 'legacy',
      serviceId: 'offline',
      model: 'legacy',
      createdAt: 1,
      updatedAt: 1,
      completed: true,
      bookId: book.id,
      messages: [
        ChatMessage.humanText('红色信封'),
        ChatMessage.ai('First reply [1]'),
        ChatMessage.humanText('他呢'),
        ChatMessage.ai('Follow-up reply [1]'),
      ],
      evidence: {
        for (final (i, scope) in [(1, 'read'), (3, 'whole')])
          i: BookEvidence(
              scope: scope,
              citations: [BookCitation.match(1, passage, '红色信封藏在窗下')]),
      },
    );
    await AiHistoryStore.upsertEntry(entry);
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.messages, hasLength(4));
    expect(saved.evidence.keys, [1, 3]);
    expect(jsonEncode(saved.toJson()), isNot(contains('藏在窗下')));
    expect(saved.evidence[1]?.scope, 'read');
    expect(saved.evidence[3]?.scope, 'whole');
    await BookIndex.instance.remove(book.id);
    for (final e in saved.evidence.values) {
      final c = e.citations.single;
      expect(c.number, 1);
      final p = await BookIndex.instance.resolve(book, c.locator, c.digest);
      expect(c.quote(p!), '红色信封藏在窗下');
    }
    await AiHistoryStore.upsertEntry(saved.copyWith(messages: [
      ...saved.messages.take(3),
      ChatMessage.ai('Replacement without evidence')
    ], evidence: const {}));
    expect((await AiHistoryStore.readHistory()).single.evidence.keys, [1]);
  });
}
