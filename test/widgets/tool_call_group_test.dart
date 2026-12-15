import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'coalesced tool calls hide detail but show errors and expand again',
      (t) async {
    const steps = [
      ParsedToolStep(name: 'current_time', status: 'success'),
      ParsedToolStep(name: 'book_content_search', status: 'failed')
    ];
    expect(
        collapsibleTool(
            const ParsedToolStep(name: 'create_book_note', status: 'success')),
        isFalse);
    await t.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
            body:
                ToolCallGroup(steps: steps, buildTile: (s) => Text(s.name)))));
    await t.pumpAndSettle();
    expect(find.text('Some calls failed'), findsOneWidget);
    expect(find.text('current_time'), findsNothing);
    await t.tap(find.byType(ExpansionTile));
    await t.pumpAndSettle();
    expect(find.text('book_content_search'), findsOneWidget);
    await t.tap(find.text('Some calls failed'));
    await t.pumpAndSettle();
    expect(find.text('current_time'), findsNothing);
  });
}
