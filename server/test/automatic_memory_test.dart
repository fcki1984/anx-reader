import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/automatic_memory.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

import 'memory_model_fixture.dart';

void main() {
  test(
      'the model can consider all reader expressions regardless of wording or size',
      () {
    for (final text in [
      '我不喜欢英文回答。',
      '读论文时，我希望保留原始术语。',
      '我喜欢诗歌，我偏好散文。',
      '我这次需要用英文回答。',
      '我希望你扮演编辑。',
      'My friend likes reading.',
      'If I preferred English, would you translate?',
      '书中人物说：我喜欢英文回答。',
      '下次能用中文回答吗？',
      '好',
      'Réponds toujours en français.',
      '字' * 12000,
      'v' * 50000,
      '我喜欢简短回答，但只有读小说时我喜欢详细解释。',
      '以后请称呼我「知远」。',
    ]) {
      expect(MemoryEvidence.sentences(text), [text], reason: text);
    }
    expect(
        MemoryEvidence.sentences('以下是原文：\n我喜欢英文回答。'), ['以下是原文：', '我喜欢英文回答。']);
  });

  test(
      'known material and credentials stay out without dropping independent reader text',
      () {
    const safe = '今后请先给结论。';
    const selection = 'I like poems.\n「嵌套」\nI love essays.';
    const fence = '\x60\x60\x60';
    for (final material in [
      '> 【引文】\n> 我喜欢英文回答。\n',
      '> 我喜欢英文回答。',
      '“我喜欢英文回答。”',
      '「$selection」',
      '“书中的人说\n我喜欢诗歌。”',
      'API Key: placeholder',
      'password:\nsecret-value',
      '我家住某某路12号。',
      'API_KEY=x!remainder?test-value',
      'password is\nsecret-with-punctuation!',
      '-----BEGIN PRIVATE KEY-----\nonly-a-fixture\n-----END PRIVATE KEY-----',
      'I have a token: test-only.',
      '身份证号：123456789012345678',
      '银行账户：0000 0000 0000 0000',
      'https://example.test/secret?token=redacted',
      '${fence}sh\nI prefer short examples.\n$fence',
      '~~~example\nI prefer short examples.\n~~~',
      '    I prefer examples.',
    ]) {
      expect(MemoryEvidence.sentences('$material\n$safe'), [safe],
          reason: material);
    }
    expect(
        MemoryEvidence.sentences('> 【引文】\n> 禁止记录。\n\n「$selection」\n$safe',
            selectedText: selection),
        [safe]);
    expect(MemoryEvidence.sentences('$safe\n请勿记住。'), isEmpty);
    expect(MemoryEvidence.sentences('Do not remember this. $safe'), isEmpty);
    expect(MemoryEvidence.sentences('$safe https://example.test/path'), [safe]);
  });

  test('a single long preference keeps its final condition by source index',
      () {
    final preference = '我习惯将摘录分成' + ('带颜色编号的卡片，' * 70) + '最后一张标成浅灰并注明出处。';
    final other = '甲，乙，甲，乙。';
    final input = MemoryEvidence.input([other, preference]);
    expect(input['sentences'], [other, preference]);
    final runs = input['clauseGuide'] as Map;
    expect(runs.keys, ['0', '1']);
    final parts = runs['1'] as List;
    expect(parts.map((p) => p['count'] ?? 1), [1, 69, 1]);
    expect(parts.map((p) => p['id']), [0, 1, 2]);
    expect(parts.map((p) => p['last']), [null, null, true]);
    final all = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":"all"}]}', [preference]);
    expect(all.single.text, preference);
    expect(parts.map((p) => (p['text'] as String) * (p['count'] ?? 1)).join(),
        preference);
    expect(MemoryEvidence.input(['Simple.']), isNot(contains('clauseGuide')));
    final facts = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":[0,2],"topic":"note.layout","scope":"book","value":"cards"}]}',
        MemoryEvidence.sentences(preference));
    expect(facts.single.text, preference);
  });

  test('a verbatim durable clause can exclude one-off requests on either side',
      () {
    const saved = '我习惯用深绿色标记每章新概念，附录除外';
    for (final example in [
      '请先演示黄色的效果，$saved。',
      '$saved，今天只演示黄色的效果。',
    ]) {
      final facts = MemoryEvidence.selected(
          '{"facts":[{"index":0,"quote":"$saved"}]}',
          MemoryEvidence.sentences(example));
      expect(facts.single.text, saved);
    }
  });

  test('source ranges survive earlier partial and repeated matches', () {
    final text = ['先聊历史。', '你问我喜欢短句还是长句，我常读史书，我喜欢短句，今天先演示长句。'];
    for (final locator in ['"range":[2,2]', '"quote":"我喜欢短句"']) {
      final facts = MemoryEvidence.selected(
        '{"facts":[{"index":1,$locator},{"index":1,"range":[1,1]}]}',
        text,
      );
      expect(facts.map((f) => f.text), ['我常读史书', '我喜欢短句']);
    }
    final exact = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":[2,2]},{"index":0,"range":[1,1]}]}',
        ['我喜欢短句，我常读史书，我喜欢短句，今天先演示长句。']);
    expect(exact.map((f) => f.text), ['我常读史书', '我喜欢短句']);
  });

  test('inline terms keep quoted punctuation inside the selected clause', () {
    const own = '以后请称呼我「知远」';
    const term = '以后遇到「例外，特例」一词请标红。';
    final words = ['$own，现在说说这本书。', '这次先略读，$term'];
    final guide = MemoryEvidence.input(words)['clauseGuide'] as Map;
    expect(guide['0'], hasLength(2));
    expect(guide['1'], hasLength(2));
    for (final pick in [
      '{"facts":[{"index":0,"range":[0,0]},{"index":1,"range":[1,1]}]}',
      '{"facts":[{"index":0,"quote":"$own"},{"index":1,"quote":"$term"}]}',
    ]) {
      expect(
          MemoryEvidence.selected(pick, words).map((f) => f.text), [own, term]);
    }
    const quoted = '别人说“这句，我喜欢短句，请看”，这回先读标题。';
    expect(
        () => MemoryEvidence.selected(
            '{"facts":[{"index":0,"quote":"我喜欢短句"}]}', [quoted]),
        throwsFormatException);
    expect(
        () => MemoryEvidence.selected(
            '{"facts":[{"index":0,"quote":"别人说“这句"}]}', [quoted]),
        throwsFormatException);
  });

  test('indexed clauses preserve exceptions, order and repeated words', () {
    const example = '只演示一次，习惯用短句，诗歌除外，另请朗读。';
    const preference = '习惯用短句，诗歌除外';
    final chosen = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":[1,2]}]}', [example]);
    expect(chosen.single.text, preference);
    final english = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":[1,2]}]}',
        ['Just for today, use diagrams for technical topics, except math.']);
    expect(
        english.single.text, 'use diagrams for technical topics, except math.');
    final repeated = MemoryEvidence.selected(
        '{"facts":[{"index":0,"range":[1,2]}]}', ['这回读一次；请先听写；请先听写；然后复核。']);
    expect(repeated.single.text, '请先听写；请先听写；然后复核。');
    for (final invalid in ['[2,1]', '[0,4]', '[-1,0]', '["1",2]', '[0]']) {
      expect(
          () => MemoryEvidence.selected(
              '{"facts":[{"index":0,"range":$invalid}]}', [example]),
          throwsFormatException);
    }
    expect(
        () => MemoryEvidence.selected(
            '{"facts":[{"index":0,"end":1,"range":[0,1]}]}', [example, 'More.'],
            original: '$example More.'),
        throwsFormatException);
  });

  test('only an explicit opt-out is withheld before model dispatch', () {
    for (final command in [
      '我喜欢图表。我的密码是 REDACTED。不要记住。',
      '我喜欢读英文。\n这条别记录。',
      'Do not remember this.',
      '我喜欢英文回答。不要记住。',
      '请不要记住，我喜欢游泳。',
      '不要记住这句话。我喜欢图表。',
      '不要记住我的喜好',
      'I prefer poetry. Please do not store this conversation.',
    ]) {
      expect(MemoryEvidence.sentences(command), isEmpty, reason: command);
    }
    for (final example in [
      '他说“不要记住”。',
      '这是反例：\n不要记住。',
      '请解释“不要记住”的含义。',
      '“不要记住”是一句示范。',
      '不要记住这句话吗？',
      '不要记住他人资料这个例子怎么理解？',
      'Do not save this?',
      'She said “do not remember this”.',
      '> 请不要记录。',
      '请不要删除已保存的偏好。',
      '别将书籍摘要保存成记忆。',
      '上次你把我说的不要记住理解错了。',
    ]) {
      expect(
          MemoryEvidence.sentences('$example\n今后请先给结论。'), contains('今后请先给结论。'),
          reason: example);
    }
  });

  test(
      'structured extraction preserves order, exact wording and every decision',
      () {
    final words = ['first', 'second', 'third', 'fourth'];
    expect(
        MemoryEvidence.selected('{"selected":[3,1,2,0]}', words)
            .map((s) => s.text),
        words);
    const combined = '{"facts":[{"index":0,"end":1}]}';
    final selected =
        MemoryEvidence.selected(combined, ['A.', 'B.'], original: 'A.  B.');
    expect(selected.single.text, 'A.  B.');
    expect(
        () => MemoryEvidence.selected(combined, ['A.', 'B.'],
            original: 'A.\n> omitted material\nB.'),
        throwsFormatException);
    expect(
        () => MemoryEvidence.selected(
            '{"facts":[{"index":0,"quote":"喜欢诗歌"}]}', ['我不喜欢诗歌。']),
        throwsFormatException);
    final facts = MemoryEvidence.selected(
        '{"facts":[{"index":0,"quote":"第二条"},{"index":0,"quote":"第一条"}]}',
        ['第一条，第二条']);
    expect(facts.map((s) => s.text), ['第一条', '第二条']);
    for (final decision in [
      '{"selected":["invented"]}',
      '{"selected":[4]}',
      '{"facts":[{"index":0,"quote":"invented"}]}',
      '{"facts":[{"index":0,"end":10}]}',
    ]) {
      expect(() => MemoryEvidence.selected(decision, words),
          throwsFormatException);
    }
    expect(
        () => MemoryEvidence.selected(
            '{"facts":[{"index":0,"quote":"我喜欢诗歌"}]}', ['他曾经说“我喜欢诗歌”。']),
        throwsFormatException);
    expect(
        () => MemoryEvidence.reconciled(
            '{"decisions":[{"index":0,"relation":"replace","memory":99}]}',
            facts,
            ['original']),
        throwsFormatException);
    expect(
        () => MemoryEvidence.reconciled(
            '{"decisions":[{"index":0,"relation":"new"}]}',
            facts,
            ['original']),
        throwsFormatException);
  });

  test(
      'compound corrections require verbatim evidence and preserve every other clause',
      () {
    const original = '仅在校对时，保留「旧，词」；不改引号。';
    const current = '改用「新，词」。';
    const updated = '仅在校对时，改用「新，词」；不改引号。';
    MemoryFact compare(String? merged, {String text = current, String? quote}) {
      return MemoryEvidence.selected(
          jsonEncode({
            'facts': [
              {
                'index': 0,
                'correction': true,
                'relation': 'replace',
                'memory': 0,
                'topic': 'terms',
                'scope': 'editing',
                'value': 'new',
                if (merged != null) 'merged_content': merged,
                if (quote != null) 'replace_quote': quote,
              }
            ]
          }),
          [text],
          comparisonIds: ['one']).single;
    }

    expect(compare(updated).replacement(original), updated);
    expect(compare(null, text: updated).replacement(original), updated);
    for (final proposal in [
      null,
      current,
      '改用「新，词」；不改引号。',
      '仅在校对时，改用「新，词」；改引号。',
      '仅在校对时，模型杜撰；不改引号。',
      '仅在校对时。改用「新，词」；不改引号。'
    ]) {
      expect(compare(proposal).replacement(original), isNull, reason: proposal);
    }
    expect(compare(updated, quote: '旧').replacement(original), isNull);
    expect(
        compare('标题改用英文并保留编号。', text: '标题改用英文。', quote: '标题用中文')
            .replacement('标题用中文并保留编号。'),
        '标题改用英文并保留编号。');
    for (final proposal in [null, '标题改用英文。']) {
      expect(compare(proposal, text: '标题改用英文。').replacement('标题用中文并保留编号。'),
          isNull);
    }
    expect(
        compare(null, text: '标题改用英文。', quote: '标题用中文')
            .replacement('标题用中文并保留编号。'),
        '标题改用英文并保留编号。');
    expect(compare(null, text: '改用英文。', quote: '原文').replacement('原文和原文都要保留。'),
        isNull);
    expect(
        compare(null, text: '默认温度改为 0.6。', quote: '默认温度用 0.8。')
            .replacement('默认温度用 0.8。'),
        '默认温度改为 0.6。');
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
      result.prepare(
          db, MemoryEvidence.selected(fixtureExtraction(sentences), sentences),
          sessionId: 's',
          messageId: 'm-${db.latestSeq}',
          revision: revision ?? db.latestSeq);
      if (result.changes.isNotEmpty) {
        db.putReadingDataRecordsInTxn(
            kind: 'memories',
            incomingRecords: result.changes,
            sourceDevice: 'synthetic');
        for (final item in result.locals.entries) {
          db.db.execute(
              'INSERT OR REPLACE INTO web_state '
              '(state_key,state_value,revision) VALUES (?,?,?)',
              ['personal-memory-v1.${item.key}', jsonEncode(item.value), 1]);
        }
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
