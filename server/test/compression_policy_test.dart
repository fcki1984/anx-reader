import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_sync_core/chat_transcript.dart';
import 'package:test/test.dart';

void main() {
  List<Document> history(int n, {String text = 'ordinary material'}) => [
        for (var i = 0; i < n; i++) ...[
          {'role': 'user', 'id': 'q$i', 'content': 'question $i $text'},
          {'role': 'assistant', 'id': 'a$i', 'content': 'reply $i $text'},
        ]
      ];

  test(
      'short-term handoff follows the configured recent tail unless set explicitly',
      () {
    for (final recent in [0, 1, 6, 36, 128]) {
      expect(CompactPlan({'recent': recent}, automatic: true).handoffTurns,
          recent);
      expect(
          CompactPlan({'recent': recent, 'handoffTurns': 0}, automatic: true)
              .handoffTurns,
          0);
      expect(
          CompactPlan({'recent': recent, 'handoffTurns': 2}, automatic: true)
              .handoffTurns,
          2);
    }
    expect(CompactPlan({}, automatic: true).handoffTurns, 6);
  });

  test(
      'automatic material follows the actual summarizer and old explicit caps still work',
      () async {
    final session = {'messages': history(165)};
    for (final (window, batch, material) in [
      (100000, 0, 0),
      (4096, 0, 0),
      (100000, 80, 0),
      (100000, 0, 1100)
    ]) {
      final plan =
          CompactPlan({'batch': batch, 'material': material, 'recent': 0})
            ..forProvider(
                {'contextLimit': window, 'maxTokens': 500, 'model': 'recap'});
      final counts = <int>[];
      final decision = <String, dynamic>{'stage': 'manual'};
      final result = await compactBranch(session, 329, (batchText) async {
        expect(estimateChatTokens(jsonEncode(batchText)),
            lessThanOrEqualTo(plan.availableFor(plan.prompt)!));
        if (material > 0) expect(batchText.length, lessThanOrEqualTo(material));
        final body = jsonDecode(batchText);
        expect(body['prior'], counts.isEmpty ? '' : 'running');
        counts.add((body['turns'] as List).length);
        return 'running';
      }, settings: plan, decision: decision);
      expect(result['throughId'], 'a164');
      expect(counts.reduce((a, b) => a + b), 165);
      expect(decision['afterTokens'], lessThan(decision['beforeTokens']));
      expect(decision['requests'], counts.length);
      expect(decision['reason'], 'manual');
      if (batch > 0) expect(counts, [80, 80, 5]);
      if (material > 0 || window == 4096) expect(counts.length, greaterThan(1));
      if (window == 100000 && batch == 0 && material == 0)
        expect(counts, [165]);
    }
  });

  test(
      'an oversized single turn may be compacted by explicit command without losing or replaying content',
      () async {
    final plan = CompactPlan({})
      ..forProvider({'contextLimit': 2200, 'maxTokens': 512});
    final repeated = '漢字🚀"\\\n\u0001' * 1800;
    final session = {'messages': history(1, text: repeated)};
    final restored = {'user': StringBuffer(), 'assistant': StringBuffer()};
    int index = 0;
    final result = await compactBranch(session, 1, (data) async {
      final body = jsonDecode(data);
      expect(body['fragment']['index'], ++index);
      expect(estimateChatTokens(jsonEncode(data)),
          lessThanOrEqualTo(plan.availableFor(plan.prompt)!));
      for (final row in body['turns'].single) {
        restored[row['role']]!.write(row['content']);
      }
      return 'recap';
    }, settings: plan);
    expect(result['throughId'], 'a0');
    expect(index, greaterThan(1));
    for (final row in session['messages']!) {
      expect(restored[row['role']].toString(), row['content']);
    }
  });

  test('a completed synopsis is not rejected by a different local tokenizer',
      () async {
    final session = {'messages': history(4, text: '内容' * 100)};
    final plan = CompactPlan({'output': 10})
      ..forProvider({'contextLimit': 16384});
    const result = '这是一个完整的中文摘要。';
    expect(estimateChatTokens(result), greaterThan(plan.requestedOutput));
    final compact =
        await compactBranch(session, 7, (_) async => result, settings: plan);
    expect(compact['summary'], result);
  });

  test('genuine request failures do not cause repeated paid calls', () async {
    for (final error in [
      AiFailure('model_length'),
      AiFailure('model_5xx'),
      const FormatException('bad result')
    ]) {
      var calls = 0;
      final prior = {'throughId': 'a0', 'text': 'untouched'};
      final session = {'messages': history(6), 'contextSummary': prior};
      await expectLater(
          compactBranch(session, 11, (data) async {
            calls++;
            throw error;
          }, settings: CompactPlan({'retries': 30})),
          throwsA(same(error)));
      expect(calls, 1);
      expect(session['contextSummary'], prior);
    }
    expect(
        () =>
            CompactPlan({'output': 3000})..forProvider({'contextLimit': 3000}),
        throwsA(isA<ModelInputTooLarge>()));
  });

  test(
      'a valid hit allows background deferral only between trigger and hard limit',
      () async {
    for (final (pending, warm, cold, expected) in [
      (1500, true, false, 'warm'),
      (1500, false, false, 'trigger'),
      (1900, true, false, 'window'),
      (1500, true, true, 'idle'),
      (10, true, false, 'below')
    ]) {
      var calls = 0;
      final decision = <String, dynamic>{'stage': 'before'};
      await compactBranch({'messages': history(4)}, 7, (data) async {
        calls++;
        return 'shorter';
      },
          limit: 2000,
          settings: CompactPlan({'recent': 1, 'trigger': 80}, automatic: true),
          decision: decision,
          pending: pending,
          cold: cold,
          deferWarm: warm);
      expect(decision['reason'], expected, reason: decision.toString());
      expect(calls, expected == 'warm' || expected == 'below' ? 0 : 1);
    }
  });

  test(
      'only selected, recent non-sensitive tool outcomes reach the foreground handoff',
      () {
    final messages = history(4);
    messages[1]['toolSteps'] = [
      {
        'name': 'assistant_progress',
        'status': 'success',
        'text': 'PRIVATE-COMMENT'
      },
      {
        'name': 'search_book',
        'status': 'failed',
        'code': 'tool_failed',
        'query': 'SECRET'
      },
      {
        'name': 'calculator',
        'status': 'success',
        'expression': '7*6',
        'result': 42,
        'arguments': 'SECRET'
      },
      {
        'name': 'create_book_note',
        'status': 'success',
        'requiresConfirmation': true,
        'raw': 'SECRET'
      }
    ];
    messages[3]['toolSteps'] = [
      {'name': 'assistant_progress', 'status': 'success', 'text': 'SIBLING'}
    ];
    messages
        .add({'role': 'user', 'content': 'current', 'id': 'new', 'parent': 0});
    final session = {'messages': messages};
    final original = jsonEncode(session);
    for (final (tip, budget, remaining) in [
      (2, 8000, 1),
      (4, 8000, 0),
      (6, 8000, -1),
      (8, 8000, -1),
      (2, 10, 1)
    ]) {
      final prompt = ConversationCodec.prompt(session, tip: tip);
      final report = applyWorkingHandoff(session, tip, prompt,
          ttl: 2, budget: budget, overhead: 20);
      if (remaining < 0) {
        expect(report, isNull);
      } else {
        expect(report!['throughId'], 'a0');
        expect(report['remaining'], remaining);
        expect(report['used'], budget > 10);
        if (budget > 10) {
          expect(prompt.last['content'], contains('7*6'));
          expect(prompt.last['content'], contains('"result":42'));
          expect(prompt.last['content'], contains('"status":"failed"'));
          expect(prompt.last['content'], contains('requiresConfirmation'));
        } else {
          expect(report['partial'], true);
          expect(prompt.last['content'], isNot(contains('7*6')));
        }
      }
      expect(jsonEncode(report), isNot(contains('7*6')));
      expect(jsonEncode(prompt), isNot(matches(r'SECRET|PRIVATE|SIBLING')));
      expect(jsonEncode(session), original);
    }
  });

  test(
      'old and sibling checkpoints are kept across switches, edits, native echo and path-local clear',
      () {
    Document row = ConversationCodec.append(
        null,
        {
          'id': 's',
          'updatedAtMs': 1,
          'messages': history(3),
          'contextSummary': {'throughId': 'a0', 'text': 'SHARED'}
        },
        0);
    int revision = 1;
    Document view() => ConversationCodec.web(row, revision);
    void update(Document patch) {
      row = ConversationCodec.append(
          row, {...view(), ...patch, 'updatedAtMs': revision + 1}, revision++);
    }

    update({
      'contextSummary': {'throughId': 'a2', 'text': 'FIRST'}
    });
    update({
      'editMessageId': 'q1',
      'continueFrom': 5,
      'messages': [
        ...view()['messages'],
        {'id': 'other-q', 'role': 'user', 'content': 'edited'}
      ]
    });
    expect(view()['contextSummary']['text'], 'SHARED');
    update({
      'continueFrom': 6,
      'messages': [
        ...view()['messages'],
        {'id': 'other-a', 'role': 'assistant', 'content': 'edited answer'}
      ],
      'contextSummary': {'throughId': 'other-a', 'text': 'SECOND'},
    });
    expect(view()['contextSummaries'], hasLength(3));
    update({
      'activeTip': 5,
      'contextSummaries': [
        {'throughId': 'a1', 'text': 'FORGED'}
      ]
    });
    expect(view()['contextSummary']['text'], 'FIRST');
    expect(jsonEncode(view()), isNot(contains('FORGED')));
    row = ConversationCodec.mergeNative(
        row, ConversationCodec.forClient(row)..remove('_webMeta'));
    expect(view()['contextSummaries'], hasLength(3));
    for (final (tip, summary, wrong) in [
      (5, 'FIRST', 'SECOND'),
      (7, 'SECOND', 'FIRST')
    ]) {
      final path = ConversationCodec.branch(view(), tip: tip);
      expect(ConversationCodec.summaryForPath(view(), path)!['text'], summary);
      expect(jsonEncode(ConversationCodec.prompt(view(), tip: tip)),
          isNot(contains(wrong)));
    }
    update({'activeTip': 7, 'contextSummary': null});
    expect(view()['contextSummary'], isNull);
    expect(jsonEncode(view()), isNot(matches('SHARED|SECOND')));
    update({'activeTip': 5});
    expect(view()['contextSummary']['text'], 'FIRST');
    expect(view()['messages'], hasLength(8));
  });

  test(
      'an explicit rebuild at an earlier frontier supersedes a deeper result on that path',
      () {
    final row = ConversationCodec.append(
        null,
        {
          'id': 's',
          'updatedAtMs': 1,
          'messages': history(3),
          'contextSummary': {'throughId': 'a2', 'text': 'OLD-LONG'}
        },
        0);
    final updated = ConversationCodec.append(
        row,
        {
          ...ConversationCodec.web(row, 1),
          'updatedAtMs': 2,
          'contextSummary': {'throughId': 'a1', 'text': 'REBUILT'}
        },
        1);
    final session = ConversationCodec.web(updated, 2);
    expect(session['contextSummary']['text'], 'REBUILT');
    final prompt = jsonEncode(ConversationCodec.prompt(session));
    expect(prompt, contains('REBUILT'));
    expect(prompt, contains('question 2'));
    expect(prompt, isNot(contains('OLD-LONG')));
  });

  test(
      'recall reaches late terms and fills budget past oversized or low-ranked pairs',
      () {
    final messages = history(10);
    for (final row in messages) {
      row['content'] = '日本語のかな lateword ${row["id"]}';
    }
    messages[19]['content'] = 'lateword ${"巨" * 10000}';
    messages.add({'id': 'latest', 'role': 'user', 'content': 'new'});
    final session = {
      'messages': messages,
      'contextSummary': {'throughId': 'a9', 'text': 'saved'}
    };
    for (final q in [
      '${List.generate(90, (i) => "filler$i").join(" ")} lateword',
      'かな',
      '本'
    ]) {
      final prompt = ConversationCodec.prompt(session, tip: 20);
      final recalled = recallTurns(session, 20, q, prompt,
          inputBudget: 7000, overhead: 20, options: {'material': 0});
      expect(recalled, hasLength(9));
      expect(recalled.first, ['q8', 'a8']);
      expect(recalled.last, ['q0', 'a0']);
      expect(jsonEncode(prompt), isNot(contains('巨')));
    }
  });
}
