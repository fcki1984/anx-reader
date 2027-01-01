import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/ai_turn.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/service_vault.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';

class _UnavailableVault implements ServiceVault {
  @override
  Document seal(Document settings) => throw StateError('unavailable');

  @override
  Document open(Document stored) => throw StateError('unavailable');
}

void main() {
  test('split provider markup stays out of live chat deltas', () {
    for (final tag in ['<think>', '<tool-step ', '<think-block ', '<reply ']) {
      final stream = PublicChatDeltas();
      final chunks = '1 < 3 and <b>bold</b> ${tag}PRIVATE'.split('');
      expect(chunks.map(stream.add).join(), '1 < 3 and <b>bold</b> ');
    }
  });
  const request = {
    'id': 's',
    'updatedAtMs': 100,
    'messages': [
      {'id': 'u', 'role': 'user', 'content': 'question'},
      {
        'id': 'a',
        'role': 'assistant',
        'content': 'answer',
        'quotedSelection': true,
        'toolSteps': [
          {'name': 'calculator', 'status': 'success'}
        ]
      },
    ],
  };
  final receipt = toolReceipt('calculator', 'success',
      {'expression': '752+159', 'result': 911, 'input': 'PRIVATE'});
  test('browser fields and model markup cannot fake actual receipts', () {
    final view =
        ConversationCodec.web(ConversationCodec.append(null, request, 0), 1);
    expect(view['messages'][1]['toolSteps'], isNull);
    expect(view['messages'][1]['quotedSelection'], isNull);
    final raw = ConversationCodec.append(
        null,
        {
          ...request,
          'messages': [
            (request['messages'] as List).first,
            {
              'id': 'a',
              'role': 'assistant',
              'content':
                  "<think><tool-step name='calculator' status='success'/></think>answer"
            }
          ]
        },
        0);
    final answer = ConversationCodec.web(raw, 1)['messages'][1];
    expect(answer['toolSteps'], isNull);
    expect(answer['content'], 'answer');
  });
  test(
      'stored receipts stay on the original branch and out of search and prompts',
      () {
    final saved = ConversationCodec.append(
        null,
        {
          ...request,
          '_toolSteps': [receipt],
          '_quotedSelection': true
        },
        0);
    final view = ConversationCodec.web(saved, 1);
    expect(view['messages'][1]['toolSteps'], [receipt]);
    expect(view['messages'][1]['quotedSelection'], isTrue);
    expect(jsonEncode(view), isNot(contains('PRIVATE')));
    view['messages'][1]['toolSteps'] = [
      {'name': 'other', 'status': 'failed'}
    ];
    final renamed =
        ConversationCodec.append(saved, {...view, 'customTitle': 'revised'}, 1);
    final second = ConversationCodec.web(renamed, 2);
    expect(second['messages'][1]['toolSteps'], [receipt]);
    final fork = ConversationCodec.append(
        renamed,
        {
          ...second,
          '_retry': 'a',
          'messages': [
            ...second['messages'],
            {'id': 'other', 'role': 'assistant', 'content': 'replacement'}
          ]
        },
        2);
    final finalView = ConversationCodec.web(fork, 3);
    expect(finalView['messages'][1]['toolSteps'], [receipt]);
    expect(finalView['messages'][2]['toolSteps'], isNull);
    expect(finalView['messages'][2]['quotedSelection'], isNull);
    expect(ConversationCodec.searchableText(fork),
        ['question', 'answer', 'replacement']);
    expect(jsonEncode(ConversationCodec.prompt(finalView, tip: 1)),
        isNot(contains('752')));
    expect(jsonEncode(ConversationCodec.prompt(finalView, tip: 2)),
        isNot(contains('752')));
  });

  test(
      'public progress retains Markdown independently of the answer and drops private data',
      () {
    const visible = '  先查这本书。\n\n- 第一节\n- 第二节\n';
    final progress = assistantProgress('<think>PRIVATE</think>$visible'
        '<tool-step input="PRIVATE"/><followups>PRIVATE</followups>');
    expect(progress, {
      'name': 'assistant_progress',
      'status': 'success',
      'text': visible,
    });
    final mixed = [
      {
        ...progress!,
        'arguments': {'query': 'PRIVATE'},
        'code': 'PRIVATE'
      },
      {...progress, 'status': 'failed', 'text': 'PRIVATE'},
      {...progress, 'text': 'Bearer PRIVATE'},
      {...progress, 'text': '<think>PRIVATE'},
      {...progress, 'text': 'password=PRIVATE'},
      {...receipt, 'input': 'PRIVATE', 'text': 'PRIVATE'},
    ];
    expect(toolReceipt('assistant_progress', 'success', {'text': 'PRIVATE'}),
        {'name': 'other', 'status': 'success'});
    final saved = ConversationCodec.append(
        null,
        {
          ...request,
          '_toolSteps': mixed,
        },
        0);
    expect(jsonEncode(saved), isNot(contains('PRIVATE')));
    final view = ConversationCodec.web(saved, 1);
    expect(view['messages'].last['toolSteps'], [progress, receipt]);
    expect(view['messages'].last['content'], 'answer');
    expect(jsonEncode(ConversationCodec.prompt(view)), isNot(contains('第一节')));
    expect(ConversationCodec.searchableText(saved), ['question', 'answer']);
    expect(incompleteToolAnswer([progress, receipt]), contains('成功 1 项'));
    saved['_webMeta'].last['toolSteps'].first['arguments'] = 'PRIVATE';
    final cloned = ConversationCodec.clone(saved, 1, 'copy', 1, 200);
    expect(jsonEncode(cloned), isNot(contains('PRIVATE')));
    expect(cloned['_webMeta'].last['toolSteps'], [progress, receipt]);
  });

  test('a long timeline remains ordered through reopen, branching and cloning',
      () {
    final steps = [
      for (var n = 0; n < 180; n++) ...[
        assistantProgress('第 $n 步')!,
        toolReceipt('render_visualization', 'success', {'viewIndex': n}),
      ],
      toolReceipt('search_web', 'failed', {'code': 'search_429'}),
    ];
    final saved =
        ConversationCodec.append(null, {...request, '_toolSteps': steps}, 0);
    final first = ConversationCodec.web(jsonDecode(jsonEncode(saved)), 1);
    expect(first['messages'].last['toolSteps'], steps);
    // A follow-up only echoes the committed message identity and content.
    // The full timeline is authoritative on the server.
    for (final m in first['messages']) {
      m.remove('toolSteps');
    }
    final branch = ConversationCodec.append(
        saved,
        {
          ...first,
          '_retry': 'a',
          '_toolSteps': [assistantProgress('重新核实'), receipt],
          'messages': [
            ...first['messages'],
            {'id': 'second', 'role': 'assistant', 'content': '重答'},
          ]
        },
        1);
    final after = ConversationCodec.web(branch, 2);
    expect(after['messages'][1]['toolSteps'], steps);
    expect(after['messages'].last['toolSteps'],
        [assistantProgress('重新核实'), receipt]);
    expect(ConversationCodec.branch(after).last['content'], '重答');
    expect(
        jsonEncode(ConversationCodec.prompt(after)), isNot(contains('重新核实')));
    final copy = ConversationCodec.clone(branch, 2, 'copy', 1, 200);
    expect(ConversationCodec.web(copy, 3)['messages'][1]['toolSteps'], steps);
    final nativeSteps = messageToolReceipts({
      'type': 'ai',
      'reasoningContent':
          "<tool-step name='calculator' status='success'/>" * 150,
    }, null, allowLegacy: true);
    expect(nativeSteps, hasLength(150));
  });

  test('proposal summaries distinguish pending work from unchanged items', () {
    for (final count in [0, 4]) {
      final result = {
        'count': count,
        'unchangedCount': 3,
        'requiresConfirmation': count > 0,
        if (count == 0) 'unchanged': true,
      };
      final raw = toolReceipt('apply_book_tags', 'success', {
        ...result,
        'arguments': 'PRIVATE',
        'drafts': ['PRIVATE'],
      });
      final before = {
        'name': 'apply_book_tags',
        'status': 'success',
        ...result
      };
      expect(raw, before);
      expect(messageToolReceipts({'type': 'ai'}, [raw], allowLegacy: false),
          [before]);
    }
  });

  test('long calculations and text-only view indices survive receipt filtering',
      () {
    final expression = List.filled(90, '1').join(' + ');
    final calculation = toolReceipt('calculator', 'success', {
      'expression': expression,
      'result': '90',
      'args': 'PRIVATE',
    });
    final view = toolReceipt('render_visualization', 'failed',
        {'viewIndex': 3, 'html': 'PRIVATE', 'fallback': 'PRIVATE'});
    expect(calculation['expression'], expression);
    expect(view,
        {'name': 'render_visualization', 'status': 'failed', 'viewIndex': 3});
    final saved = messageToolReceipts({'type': 'ai'}, [calculation, view],
        allowLegacy: false);
    expect(saved, [calculation, view]);
    expect(jsonEncode(saved), isNot(contains('PRIVATE')));
  });

  test(
      'Web citations retain their identifiers beyond the old native export limit',
      () {
    final citations = [
      for (var i = 1; i <= 750; ++i)
        {
          'bookKey': 'md5:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          'bookTitle': '文集',
          'index': i,
          'excerpt': '摘录 $i'
        },
    ];
    final source =
        toolReceipt('search_book', 'success', {'passages': citations});
    final saved = ConversationCodec.append(
        null,
        {
          ...request,
          '_toolSteps': [source],
          'messages': [
            (request['messages'] as List).first,
            {
              'id': 'a',
              'role': 'assistant',
              'content': '引用 [750]',
              'citations': citations
            },
          ],
        },
        0);
    final after = ConversationCodec.web(saved, 1)['messages'].last;
    expect(after['citations'], citations);
    expect(after['toolSteps'].single['details'].last['index'], 750);
    expect(after['toolSteps'].single['details'].last['excerpt'], '摘录 750');
  });

  test(
      'legacy server failure summaries allow retry without mislabeling real answers',
      () {
    final steps = [
      toolReceipt('search_notes', 'failed', {'code': 'tool_failed'})
    ];
    const summary = '模型没有返回回复正文。工具执行失败，请稍后重试。\n已完成 0 项，失败 1 项，跳过 0 项。';
    final stamp = HlcTimestamp(wallTimeMs: 1, counter: 0, nodeId: 'fixture');
    Document thought(String text) => CloudNoteRow(
        serverSeq: 1,
        aiReplyJson: jsonEncode({'toolSteps': steps}),
        record: SyncNoteRecord(
          noteKey: 'answer',
          bookKey: 'book',
          cfi: 'anchor',
          type: 'thought:v1:ai:second:first',
          content: '引用',
          chapter: '章节',
          color: '66CCFF',
          styleHlc: stamp,
          readerNote: text,
          readerNoteHlc: stamp,
          createTimeIso: '2027-01-01',
          updateTimeIso: '2027-01-01',
          isDeleted: false,
          deleteHlc: stamp,
        )).toApiJson();
    expect(thought(summary)['interruption'], 'interrupted');
    expect(thought('$summary\n实际查到的内容')['interruption'], isNull);
    final saved = ConversationCodec.append(
        null,
        {
          ...request,
          '_toolSteps': steps,
          'messages': [
            (request['messages'] as List).first,
            {'id': 'a', 'role': 'assistant', 'content': summary},
          ]
        },
        0);
    final after = ConversationCodec.web(saved, 1);
    expect(after['messages'].last['interruption'], 'interrupted');
    expect(after['messages'].last['content'], summary);
    expect(ConversationCodec.questionForRetry(after, 'a'), 0);
    expect(isLegacyToolFailure(summary, []), isFalse);
    expect(isLegacyToolFailure(summary, [receipt]), isFalse);
    expect(
        isLegacyToolFailure(
            '模型没有返回回复正文。请求的对象超出本轮授权范围，本批均未执行。\n已完成 0 项，失败 0 项，跳过 1 项。', [
          toolReceipt('read_chapter', 'skipped', {'code': 'tool_scope'})
        ]),
        isTrue);
  });

  test(
      'legacy search fallback needs the matching failed search and no new answer',
      () {
    const failure = '本次没查到可核实的最新消息。搜索服务暂时不可用，请稍后重试。';
    final search = toolReceipt('search_web', 'failed', {'code': 'search_5xx'});
    expect(isLegacyToolFailure(failure, [search]), isTrue);
    expect(isLegacyToolFailure('$failure\n752+159 = 911', [search, receipt]),
        isTrue);
    expect(isLegacyToolFailure('$failure\n这里有新内容。', [search]), isFalse);
    expect(
        isLegacyToolFailure(failure, [
          toolReceipt('search_web', 'success', {'results': []})
        ]),
        isFalse);
    expect(
        isLegacyToolFailure(failure, [
          toolReceipt('search_web', 'failed', {'code': 'search_401'})
        ]),
        isFalse);
    expect(isLegacyToolFailure(failure, [assistantProgress('先核实。')!, search]),
        isFalse);
  });

  group('durable tool checkpoints', () {
    late CloudDatabase db;
    late ServiceVault vault;
    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('anx-tool-turn-');
      addTearDown(() => dir.delete(recursive: true));
      db = CloudDatabase.open(dir.path);
      addTearDown(db.close);
      vault = ServiceVault(dir.path);
    });
    AiTurn turn(String id) => AiTurn(db, id, 'fingerprint', 'device', vault);
    Map read() => db.db.select('SELECT * FROM ai_turns').single;

    for (final status in ['failed', 'stopped', 'interrupted']) {
      test(
          'a late tool call moves already streamed text out of the answer before $status',
          () {
        final t = turn('original')..reserve();
        t.record('delta', {'text': '先计算。'});
        final progress = assistantProgress('先计算。')!;
        t.record('toolSteps', {
          'steps': [progress],
          'resetText': true
        });
        expect(t.live['text'], isNull);
        expect(jsonDecode(read()['snapshot']), {
          'toolSteps': [progress]
        });
        final steps = [
          progress,
          for (var i = 0; i < 145; ++i) receipt,
          assistantProgress('再查阅。')!,
          toolReceipt('search_notes', 'pending'),
        ];
        t.record('toolSteps', {'steps': steps});
        expect(t.live['toolSteps'], steps);
        t.record('delta', {'text': '最终正文'});
        t.record('toolSteps', {
          'steps': [...steps, receipt]
        });
        if (status == 'interrupted') {
          t.interruptForShutdown();
        } else if (status == 'failed') {
          t.record('error', AiFailure('model_5xx').details);
        } else {
          t.record('stopped', {'interruption': 'stopped'});
        }
        final row = read();
        expect(row['status'], status);
        final data = jsonDecode(row['snapshot']);
        expect(data['toolSteps'], [...steps, receipt]);
        expect(data['text'], '最终正文');
        expect(data['messageId'], isNull);
      });
    }

    test('a retry exposes only the original, still available book editions',
        () {
      for (final (key, title, sha) in [
        ('current', '同名书', 'one'),
        ('other', '同名书', 'two'),
      ]) {
        db.db.execute('''
          INSERT INTO books(book_key,title,file_sha256,create_time_iso,meta_hlc,
            progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
          VALUES (?,?,?,'2027-01-01','','2027-01-01','','',1)
        ''', [key, title, sha]);
      }
      final original = turn('original')..reserve(bookKey: 'current');
      final failure = AiFailure('agent_5xx');
      final steps = <Document>[];
      for (final name in ['search_book', 'search_notes']) {
        final scope = jsonEncode([
          'current',
          'one',
          false,
          [
            jsonEncode(['other', 'two'])
          ],
          if (name == 'search_book')
            ['PRIVATE-agent', 'PRIVATE-model', 'PRIVATE-url', 'openai'],
        ]);
        original.rememberFailure(
            name, {'query': 'PRIVATE-content'}, failure, scope);
        steps.add(toolReceipt(name, 'failed', failure.details));
      }
      original.record('toolSteps', {'steps': steps});
      original.record('error', AiFailure('model_empty').details);
      final raw = read();
      final data = jsonDecode(raw['snapshot']) as Document;
      // The old layout had no explicit retryToolNames. Derive only eligible
      // tools and editions from the authenticated replay record in both cases.
      Document scope() => AiTurn.retryScopeFor(db, vault, raw, data);
      final expected = {
        'retryToolNames': ['search_book', 'search_notes'],
        'retryScope': {
          'library': false,
          'otherBooks': [
            {'bookKey': 'other', 'title': '同名书', 'fileSha256': 'two'}
          ],
        }
      };
      expect(scope(), expected);
      data.remove('retryToolNames');
      expect(scope(), expected);
      expect(raw['snapshot'], isNot(contains('PRIVATE')));
      expect(raw['snapshot'], isNot(contains('同名书')));
      expect(AiTurn.retryScopeFor(db, _UnavailableVault(), raw, data),
          {'canRetryReadOnly': false, 'retryScopeIssue': 'unknown'});
      const unavailable = {
        'canRetryReadOnly': false,
        'retryScopeIssue': 'unavailable'
      };
      for (final key in ['current', 'other']) {
        db.db.execute(
            "UPDATE books SET file_sha256='another-version' WHERE book_key=?",
            [key]);
        expect(scope(), unavailable);
        db.db.execute("UPDATE books SET file_sha256=? WHERE book_key=?",
            [key == 'current' ? 'one' : 'two', key]);
        expect(scope(), expected);
      }
      db.db.execute("UPDATE books SET is_deleted=1 WHERE book_key='other'");
      expect(scope(), unavailable);
    });

    for (final range in ['library', 'unsupported', 'web']) {
      test('retry scope $range never substitutes a broader book grant', () {
        final original = turn('original')..reserve();
        final name = range == 'web' ? 'search_web' : 'search_book';
        final scope = switch (range) {
          'library' => jsonEncode(['', null, true, [], null]),
          'web' => jsonEncode(['PRIVATE-url', null]),
          _ => jsonEncode(['', null]),
        };
        final failure = AiFailure('agent_5xx');
        original.rememberFailure(name, {'query': 'PRIVATE'}, failure, scope);
        original.record('toolSteps', {
          'steps': [toolReceipt(name, 'failed', failure.details)]
        });
        original.record('error', AiFailure('model_empty').details);
        final raw = read();
        final visible =
            AiTurn.retryScopeFor(db, vault, raw, jsonDecode(raw['snapshot']));
        expect(
            visible,
            switch (range) {
              'library' => {
                  'retryToolNames': ['search_book'],
                  'retryScope': {'library': true, 'otherBooks': []}
                },
              'web' => {},
              _ => {'canRetryReadOnly': false, 'retryScopeIssue': 'unknown'},
            });
      });
    }

    test(
        'a successful retry retires only identical failed queries in the same scope',
        () {
      final original = turn('original')..reserve();
      final failure = AiFailure('tool_failed');
      final steps = [
        for (final name in ['search_book', 'search_book', 'search_web'])
          toolReceipt(name, 'failed', failure.details),
      ];
      final query = {
        'query': 'PRIVATE',
        'filters': ['chapter']
      };
      original.rememberFailure('search_book', query, failure, 'a');
      original.rememberFailure('search_book', {'query': 'other'}, failure, 'a');
      original.rememberFailure('search_web', query, failure, 'network');
      original.record('toolSteps', {'steps': steps});
      expect(read()['retry_sealed'], isNotNull);
      original.rememberRecovery('search_book', {'query': 'other'}, 'b');
      original.rememberRecovery(
          'search_book',
          {
            'filters': ['chapter'],
            'query': 'PRIVATE'
          },
          'a');
      original.rememberRecovery('search_web', query, 'network');
      original.record('toolSteps', {
        'steps': [
          ...steps,
          toolReceipt('search_book', 'success'),
          toolReceipt('search_web', 'success'),
        ],
      });
      original.record('error', AiFailure('model_empty').details);
      final row = read();
      final data = jsonDecode(row['snapshot']);
      expect(data['retryToolNames'], ['search_book']);
      expect(data['toolSteps'], hasLength(5));
      expect(data['text'], isNull);
      final retry = turn('retry')..loadFailures('original', row, data);
      expect(retry.replayQueries((_, args) => 'a').single.args,
          {'query': 'other'});
      expect(row['snapshot'], isNot(contains('PRIVATE')));
    });

    test('resolved failures are removed from the sealed checkpoint on stop',
        () async {
      final original = turn('original')..reserve();
      final failure = AiFailure('search_timeout');
      final query = {'query': 'PRIVATE'};
      final failed = toolReceipt('search_web', 'failed', failure.details);
      original.record('toolSteps', {
        'steps': [failed]
      });
      original.rememberFailure('search_web', query, failure, 'target');
      await Future<void>.delayed(const Duration(milliseconds: 520));
      original.flushPending();
      expect(read()['retry_sealed'], isNotNull);
      original.rememberRecovery('search_web', query, 'target');
      final steps = [
        failed,
        toolReceipt('search_web', 'success', {'results': []})
      ];
      original.record('toolSteps', {'steps': steps});
      original.record('stopped', {'interruption': 'stopped'});
      final row = read();
      expect(row['retry_sealed'], isNull);
      expect(jsonDecode(row['snapshot']), {'toolSteps': steps});
      expect(
          () => turn('another')
              .loadFailures('original', row, jsonDecode(row['snapshot'])),
          throwsA(isA<ConversationConflict>()));
    });

    test(
        'an unavailable vault leaves the public timeline and no plaintext replay',
        () {
      final original =
          AiTurn(db, 'test', 'fingerprint', 'device', _UnavailableVault())
            ..reserve();
      final failure = AiFailure('search_timeout');
      final step = toolReceipt('search_web', 'failed', failure.details);
      original.rememberFailure(
          'search_web', {'query': 'PRIVATE'}, failure, 'scope');
      original.record('toolSteps', {
        'steps': [step]
      });
      original.record('error', AiFailure('model_empty').details);
      final row = read();
      expect(row['status'], 'failed');
      expect(row['snapshot'], isNot(contains('PRIVATE')));
      expect(jsonDecode(row['snapshot'])['toolSteps'], [step]);
      expect(row['retry_sealed'], isNull);
    });

    test(
        'a burst of same-tool failures is sealed once per checkpoint and retried in order',
        () {
      final t = turn('original')..reserve();
      final steps = [assistantProgress('开始核实。')!];
      final failure = AiFailure('search_5xx');
      final scope = 'PRIVATE-SCOPE' * 5200;
      t.record('toolSteps', {'steps': List.of(steps)});
      for (var i = 0; i < 155; ++i) {
        final args = {'query': 'PRIVATE-$i'};
        t.rememberFailure(
            'search_web', args, failure, i == 0 ? scope : 'target');
        args['query'] = 'changed';
        steps.add(toolReceipt('search_web', 'failed', {'code': 'search_5xx'}));
        t.record('toolSteps', {'steps': List.of(steps)});
      }
      t.record('delta', {'text': '合成回答'});
      t.saveReply('answer', revision: 3);
      t.committed();
      final row = read();
      expect(row['status'], 'done');
      expect(row['seq'], lessThan(155));
      expect(row['snapshot'], isNot(contains('PRIVATE')));
      expect(row['retry_sealed'], isNot(contains('PRIVATE')));
      final data = jsonDecode(row['snapshot']);
      expect(data['toolSteps'], steps.skip(1).toList());
      final retry = turn('retry')..loadFailures('original', row, data);
      expect(() => retry.replayQueries((_, args) => 'target'),
          throwsA(isA<ConversationConflict>()));
      final ordered = retry.replayQueries(
          (_, args) => args['query'] == 'PRIVATE-0' ? scope : 'target');
      expect(ordered.map((q) => q.args['query']),
          [for (var i = 0; i < 155; ++i) 'PRIVATE-$i']);
    });
  });

  for (final legacy in [true, false]) {
    test(
        'native receipts survive a title edit without exposing raw output, legacy=$legacy',
        () {
      final output = Uri.encodeComponent(base64Encode(utf8.encode(jsonEncode({
        'name': 'notes_search',
        'status': 'ok',
        'data': {
          'results': ['PRIVATE'],
          'total': 5,
          'covered': 1,
          'complete': false
        }
      }))));
      final markup =
          "PRIVATE<tool-step name='notes_search' status='success' input='PRIVATE' output_b64='$output'/><tool-step name='PRIVATE' status='failed' output_b64='%%%' error='PRIVATE'/>";
      final raw = <String, dynamic>{
        'id': 'native',
        'updatedAt': 100,
        'messages': [
          {
            'type': 'human',
            'content': {'type': 'text', 'content': 'question'}
          },
          {
            'type': 'ai',
            'content': legacy ? '<think>$markup</think>answer' : 'answer',
            if (!legacy) 'reasoningContent': markup
          },
        ]
      };
      final view = ConversationCodec.web(raw, 1);
      expect(jsonEncode(view), isNot(contains('PRIVATE')));
      final expected = [
        {
          'name': 'notes_search',
          'status': 'success',
          'returned': 1,
          'total': 5,
          'covered': 1,
          'complete': false
        },
        {'name': 'other', 'status': 'failed'}
      ];
      expect(view['messages'][1]['toolSteps'], expected);
      expect(ConversationCodec.searchableText(raw), ['question', 'answer']);
      final renamed =
          ConversationCodec.append(raw, {...view, 'customTitle': 'updated'}, 1);
      expect(ConversationCodec.web(renamed, 2)['messages'][1]['toolSteps'],
          expected);
      expect(renamed['messages'], raw['messages']);
    });
  }
  test('only allowed fields and bounded numbers survive an imported summary',
      () {
    final steps = messageToolReceipts({
      'type': 'ai'
    }, [
      {
        'name': 'calculator',
        'status': 'success',
        'expression': 'PRIVATE',
        'result': 1,
        'query': 'PRIVATE',
        'returned': -1,
        'complete': 'PRIVATE',
        'offset': 999999999999
      }
    ], allowLegacy: false);
    expect(steps, [
      {'name': 'calculator', 'status': 'success'}
    ]);
  });
}
