import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {}

const _view = {
  'title': 'Compare',
  'html': '<p>Local</p>',
  'sources': [3, 9, 3]
};
const _id = VisualizationTool.id;
const _session = 'test-session';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().enabledAiToolIds = [_id];
  });

  test(
      'reader opts in, private discussions never get the tool and revocation also covers in-flight calls',
      () async {
    expect(AiToolRegistry.defaultEnabledToolIds(), isNot(contains(_id)));
    expect(
        AiToolRegistry.buildTools(
            AiToolContext(ref: _Ref(), sessionId: _session, discussion: true),
            [_id]),
        isEmpty);
    final tool = VisualizationTool(_session);
    expect(tool.run(_view), {'accepted': true});
    final grants = SessionTools(_session);
    await grants.setEnabled(_id, false);
    expect(() => tool.run(_view), throwsStateError);
    expect(VisualizationTool('other').run(_view), {'accepted': true});
    await grants.followGlobal();
    await grants.setAllOff(true);
    expect(() => tool.run(_view), throwsStateError);
    await grants.clear();
    Prefs().enabledAiToolIds = [];
    expect(() => tool.run(_view), throwsStateError);
  });

  test(
      'report stripped scripts and event handlers before showing a dead control',
      () async {
    final tool = VisualizationTool(_session);
    for (final markup in [
      '<button onclick="calculate()">Price</button>',
      '<script SRC="https://example.org/library.js"></script>',
      '<script type="module">import x from "./rates.js"</script>',
    ]) {
      final result = await tool.tool.invoke({..._view, 'html': markup});
      final error = jsonDecode(result as String);
      expect(error['status'], 'error');
      expect(error['message'], contains('addEventListener'));
      expect(error['message'], isNot(contains('example.org')));
    }
    expect(
        tool.run({
          ..._view,
          'html': '<button id="b">Price</button>'
              '<script>document.getElementById("b").addEventListener("click", () => {});</script>',
        }),
        {'accepted': true});
  });

  test('reject malformed, oversized UTF-8 input or extra actions', () {
    for (final input in [
      {..._view, 'html': ' '},
      {..._view, 'html': '题' * 90000},
      {..._view, 'title': 'T' * 161},
      {
        ..._view,
        'sources': [0]
      },
      {
        ..._view,
        'sources': ['1']
      },
      {..._view, 'send': true},
    ]) {
      expect(() => VisualizationTool.validate(input), throwsFormatException);
    }
    const raw =
        "<tool-step name='render_visualization' status='success' input_b64='!!!'/>Still readable";
    expect(chatAnswerForContext(raw), 'Still readable');
  });

  testWidgets(
      'only a complete receipt can open a view, citations resolve against this answer and disabling preserves the title',
      (tester) async {
    final tool = VisualizationTool(_session);
    final seen = <int>[];
    final drafts = <String>[];
    final accepted = jsonEncode(tool.serializeSuccess(tool.run(_view)));
    Future<void> show(String status, String? output) async {
      final step = ParsedToolStep(
          name: _id, status: status, input: jsonEncode(_view), output: output);
      expect(collapsibleTool(step), isFalse);
      await tester.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: Scaffold(
              body: SizedBox(
                  width: 270,
                  child: VisualizationStepTile(
                      step: step,
                      sessionId: _session,
                      citationNumbers: const {3},
                      onCite: seen.add,
                      onDraft: drafts.add)))));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.byType(VisualizationStepTile), findsOneWidget);
      expect(find.byType(VisualizationPage), findsNothing);
      expect(find.textContaining('<p>'), findsNothing);
    }

    final open = find.text('打开演示');
    for (final state in ['failed', 'pending']) {
      await show(state, accepted);
      expect(open, findsNothing);
    }
    for (final bad in [
      null,
      '{',
      '{}',
      '{"name":"$_id","status":"error","data":{"accepted":true}}'
    ]) {
      await show('success', bad);
      expect(open, findsNothing);
    }
    await show('success', accepted);
    expect(open, findsOneWidget);
    expect(find.text('[9]'), findsNothing);
    await tester.tap(find.text('[3]'));
    expect(seen, [3]);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(find.byType(VisualizationPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(VisualizationPage)))
        .pop('new question');
    await tester.pumpAndSettle();
    expect(drafts, ['new question']);
    await SessionTools(_session).setEnabled(_id, false);
    await show('success', accepted);
    expect(find.text('Compare'), findsOneWidget);
    expect(open, findsNothing);
  });
}
