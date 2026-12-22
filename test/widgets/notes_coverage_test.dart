import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ParsedToolStep _page(int offset, int count, int total,
        {bool clipped = false,
        bool denied = false,
        String reason = 'page_limit'}) =>
    ParsedToolStep(
        name: 'notes_search',
        status: 'success',
        output: jsonEncode({
          'status': 'ok',
          'name': 'notes_search',
          'data': {
            'offset': offset,
            'returned': count,
            'total': total,
            if (denied) 'thoughtsDenied': true,
            if (offset + count < total) ...{
              'nextOffset': offset + count,
              'reason': reason
            },
            'results': List.generate(
                count,
                (i) => {
                      'readerNote': 'private body',
                      if (clipped && i == 0) 'clipped': true
                    })
          }
        }));

Future<void> _show(WidgetTester tester, List<ParsedToolStep> steps) async {
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh', 'CN'),
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    home: Scaffold(
        body: SizedBox(
            width: 320,
            child: ListView(children: [
              if (steps.length == 1)
                ToolStepTile(step: steps.single)
              else
                ToolCallGroup(
                    steps: steps, buildTile: (s) => ToolStepTile(step: s))
            ]))),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
      'the receipt retains real coverage, missed ranges and shortened entries without IDs',
      (tester) async {
    final original = _page(100, 27, 127);
    final raw = jsonDecode(original.output!);
    raw['data'].addAll({
      'covered': 77,
      'resumeOffset': 50,
      'complete': false,
      'shortened': 2,
      'uncited': 1,
      'keyword': 'private query',
      'bookId': 12
    });
    final saved = toolReceipt(original.name, jsonEncode(raw))!;
    for (final secret in ['private body', 'private query', 'bookId']) {
      expect(saved, isNot(contains(secret)));
    }
    await _show(tester, [
      ParsedToolStep(name: original.name, status: 'success', output: saved)
    ]);
    expect(find.textContaining('已返回 77 / 127 条'), findsOneWidget);
    expect(find.textContaining('尚未返回的匹配条数 · 50'), findsOneWidget);
    expect(find.textContaining('首条未读是第 51 条'), findsOneWidget);
    expect(find.textContaining('其中 2 条内容截短'), findsOneWidget);
    expect(find.textContaining('本页有 1 条无可核验的出处编号'), findsOneWidget);
  });
  testWidgets(
      'a saved receipt displays coverage without saving source material',
      (tester) async {
    final page = _page(0, 3, 10, clipped: true);
    expect(page.output, contains('private body'));
    final saved = toolReceipt(page.name, page.output!);
    expect(saved, isNot(contains('private body')));
    expect(toolReceipt(page.name, 'private body'), isNull);
    await _show(tester,
        [ParsedToolStep(name: page.name, status: page.status, output: saved)]);
    expect(find.textContaining('第 1–3 条，共 10 条'), findsOneWidget);
    expect(find.textContaining('部分内容已截短'), findsOneWidget);
    expect(
        chatAnswerForContext(
            "<think>hidden</think><tool-step name='notes_search' output='private'/><reply text='answer'/>"),
        'answer');
    expect(
        chatAnswerForContext(
            "<tool-step name='notes_search' output='private'/>"),
        isEmpty);
  });

  testWidgets(
      'a collapsed note search shows its actual range, clipping and continuation without raw contents',
      (tester) async {
    await _show(tester, [_page(0, 50, 127)]);
    expect(find.textContaining('第 1–50 条，共 127 条'), findsOneWidget);
    expect(find.textContaining('已到本页上限，可从第 51 条继续'), findsOneWidget);
    expect(find.textContaining('private body'), findsNothing);
    await _show(
        tester, [_page(50, 9, 127, reason: 'response_budget', clipped: true)]);
    expect(find.textContaining('第 51–59 条，共 127 条'), findsOneWidget);
    expect(find.textContaining('已到长度上限，可从第 60 条继续'), findsOneWidget);
    expect(find.textContaining('部分内容已截短'), findsOneWidget);
    await _show(tester, [_page(100, 27, 127)]);
    expect(find.textContaining('第 101–127 条，共 127 条'), findsOneWidget);
    expect(find.textContaining('继续'), findsNothing);
  });
  testWidgets(
      'declined, empty, failed, old and malformed searches stay distinct',
      (tester) async {
    await _show(tester, [_page(0, 0, 0, denied: true)]);
    expect(find.textContaining('未授权检索私人想法'), findsOneWidget);
    expect(find.textContaining('没有匹配的笔记'), findsOneWidget);
    await _show(tester, [
      const ParsedToolStep(
          name: 'notes_search', status: 'failed', error: 'validation error')
    ]);
    expect(find.textContaining('笔记检索失败'), findsOneWidget);
    expect(find.textContaining('没有匹配'), findsNothing);
    for (final output in [
      '{',
      '{"status":"ok","name":"notes_search","data":{"results":[]}}',
      '{"status":"ok","name":"notes_search","data":{"results":[],"offset":0,"total":127,"returned":50}}'
    ]) {
      await _show(tester, [
        ParsedToolStep(name: 'notes_search', status: 'success', output: output)
      ]);
      expect(find.textContaining('没有匹配'), findsNothing);
      expect(find.textContaining('共 '), findsNothing);
    }
  });
  testWidgets(
      'collapsed group reports the last note page and keeps mixed failures visible',
      (tester) async {
    await _show(tester, [
      _page(0, 50, 127),
      _page(50, 9, 127, clipped: true, reason: 'response_budget'),
      const ParsedToolStep(name: 'current_time', status: 'failed')
    ]);
    expect(find.textContaining('第 51–59 条，共 127 条'), findsOneWidget);
    expect(find.textContaining('第 1–50 条'), findsNothing);
    expect(
        find.textContaining(
            L10n.of(tester.element(find.byType(ExpansionTile))).aiCallsFailed),
        findsOneWidget);
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1–50 条，共 127 条'), findsOneWidget);
    expect(find.textContaining('private body'), findsNothing);
  });
}
