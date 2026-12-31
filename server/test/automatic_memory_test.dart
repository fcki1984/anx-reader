import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/automatic_memory.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

void main() {
  test(
      'only grounded sentences are eligible, including negation and conditions',
      () {
    for (final text in [
      '我不喜欢英文回答。',
      '读论文时，我希望保留原始术语。',
      '以后请改用中文回答。',
      '我的长期目标是精读英文原著。',
      'I prefer clear explanations.',
      'From now on, please reply in Chinese.'
    ]) {
      expect(MemoryEvidence.sentences(text), [text], reason: text);
    }
    expect(MemoryEvidence.sentences('我喜欢诗歌，我偏好散文。'), ['我喜欢诗歌', '我偏好散文。']);
    const qualified = '我喜欢简短回答，但只有读小说时我喜欢详细解释。';
    expect(MemoryEvidence.sentences(qualified), [qualified]);
    for (final text in [
      '我想暂时用英文回答。',
      '我希望你扮演编辑。',
      '我喜欢读书。身份证号：123456789012345678',
      'I prefer poetry. My token is test-only.',
      '我喜欢简单回答。\nAPI Key: placeholder',
      '我喜欢读英文。\n\x60\x60\x60sh\nexample\n\x60\x60\x60',
      '我喜欢读英文。\n这条别记录。',
      '我喜欢读英文。银行卡：0000 0000 0000 0000',
      '我喜欢读英文。\n我家住某某路12号。',
      'My friend likes reading.',
      'If I preferred English, would you translate?',
      '书中人物说：我喜欢英文回答。',
      '以下是原文：\n我喜欢英文回答。',
      'My friend said:\nI prefer English.',
      '“我喜欢英文回答。”',
      '> 我喜欢英文回答。',
      '下次能用中文回答吗？',
    ]) {
      expect(MemoryEvidence.sentences(text), isEmpty, reason: text);
    }
  });

  test('a model cannot invent text or change the order of the evidence', () {
    expect(
        MemoryEvidence.selected(
            '{"selected":[1,0],"text":"invented"}', ['first', 'second']),
        ['first', 'second']);
    expect(() => MemoryEvidence.selected('{"selected":["invented"]}', ['fact']),
        throwsFormatException);
  });

  late Directory dir;
  late AnxCloudApp app;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader-auto-memory-');
    app = AnxCloudApp(dataDir: dir.path);
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  Future<Map> apply(List<String> sentences, {int? revision}) async {
    final db = app.db;
    return db.writeTxn(() {
      final result = AutomaticMemory();
      result.prepare(db, sentences,
          sessionId: 's',
          messageId: 'm-${db.latestSeq}',
          revision: revision ?? db.latestSeq);
      if (result.changes.isNotEmpty) {
        db.putReadingDataRecordsInTxn(
            kind: 'memories',
            incomingRecords: result.changes,
            sourceDevice: 'synthetic');
      }
      return result.receipt;
    });
  }

  Map<String, String> texts() {
    final all = app.db.getReadingDataRecords('memories')['records'] as Map;
    return {
      for (final e in all.entries)
        e.key: jsonDecode(ThoughtVersions.fromJson(e.value).visible!)['text']
    };
  }

  test('same-scope supersession never rewrites another scope or drops negation',
      () async {
    await apply(['读小说时，我喜欢英文回答。', '我喜欢英文回答。', '我喜欢简洁回答。']);
    final previous = texts();
    final scoped =
        previous.keys.firstWhere((id) => previous[id]!.startsWith('读小说'));
    final changed = await apply(['读小说时，以后请改用中文回答。']);
    expect(changed['updatedIds'], [scoped]);
    expect(texts()[scoped], '读小说时，以后请改用中文回答。');
    expect(texts().values, contains('我喜欢英文回答。'));
    expect((await apply(['我不再喜欢英文回答。']))['updated'], 1);
    expect((await apply(['以后请详细回答。']))['updated'], 1);
    expect(texts().values,
        unorderedEquals(['读小说时，以后请改用中文回答。', '我不再喜欢英文回答。', '以后请详细回答。']));
  });

  test(
      'distinct conditions and contradictory claims without correction are protected',
      () async {
    await apply(['我喜欢英文回答。']);
    expect((await apply(['我喜欢中文回答。']))['protected'], 1);
    expect((await apply(['读小说时，我喜欢中文回答。']))['added'], 1);
    expect(texts().values, unorderedEquals(['我喜欢英文回答。', '读小说时，我喜欢中文回答。']));
  });

  test('stale extraction cannot undo a more recent correction', () async {
    await apply(['我喜欢英文回答。']);
    final start = app.db.latestSeq;
    await apply(['以后请改用中文回答。']);
    expect((await apply(['以后请改用日文回答。'], revision: start))['protected'], 1);
    expect(texts().values.single, '以后请改用中文回答。');
  });

  test('unresolved contradictions in one statement do not overwrite each other',
      () async {
    final conflicts = await apply(['我喜欢中文回答。', '我喜欢英文回答。']);
    expect(conflicts['protected'], 2);
    expect(texts(), isEmpty);
    await apply(['I prefer answers in English.']);
    expect((await apply(['我喜欢英文回答。']))['duplicates'], 1);
    expect((await apply(['以后回复请改为中文。']))['updated'], 1);
    expect((await apply(['请以后用中文回答。']))['duplicates'], 1);
    expect(texts().values.single, '以后回复请改为中文。');
  });
}
