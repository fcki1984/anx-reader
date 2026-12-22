import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {}

const _view = {
  'title': 'Compare',
  'html': '<p>Local</p>',
  'sources': [3, 9, 3]
};
const _id = VisualizationTool.id;
const _session = 'test-session';

class _CallModel extends FakeChatModel {
  _CallModel(this.arguments) : super(responses: const []);
  final Map<String, dynamic> arguments;

  @override
  Stream<ChatResult> stream(PromptValue input,
          {FakeChatModelOptions? options}) =>
      Stream.value(ChatResult(
        id: 'preview',
        output: AIChatMessage(content: '', toolCalls: [
          AIChatMessageToolCall(
              id: 'call',
              name: _id,
              arguments: arguments,
              argumentsRaw: jsonEncode(arguments)),
        ]),
        finishReason: FinishReason.toolCalls,
        usage: const LanguageModelUsage(),
        metadata: const {},
      ));
}

class _Viewer extends VisualizationPage {
  const _Viewer({required super.key})
      : super(
            title: 'Example',
            html: '<b>local</b>',
            text: 'Readable answer',
            sessionId: _session);

  @override
  bool get supported => true;
}

class _WebPlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
          PlatformInAppWebViewWidgetCreationParams params) =>
      _WebView(params);
}

class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

class _Controller extends Fake implements InAppWebViewController {
  @override
  Future<dynamic> evaluateJavascript(
          {required String source, ContentWorld? contentWorld}) async =>
      false;
}

Widget _app(Widget child) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    locale: const Locale('en'),
    home: child);

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh'));
  });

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
      {..._view, 'text': '   '},
      {..._view, 'text': 't' * 4097},
      {..._view, 'text': 123},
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

  test('256 KiB exactly is valid and an extra UTF-8 byte is rejected', () {
    final exact = '${'界' * (VisualizationTool.maxBytes ~/ 3)}a';
    expect(utf8.encode(exact), hasLength(VisualizationTool.maxBytes));
    VisualizationTool.validate({..._view, 'html': exact});
    expect(() => VisualizationTool.validate({..._view, 'html': '${exact}a'}),
        throwsFormatException);
    expect(VisualizationTool.fallbackInput({..._view, 'text': 't' * 4097}),
        isNull);
    final tool = VisualizationTool(_session);
    expect(tool.inputJsonSchema['required'], contains('text'));
    expect(() => tool.tool.getInputFromJson(_view), throwsFormatException);
  });

  test('oversized tool calls retain just a bounded fallback when saved',
      () async {
    const text = 'Price decreases when market rates go up.';
    final model = _CallModel({..._view, 'html': '题' * 90000, 'text': text});
    final events = await CancelableLangchainRunner()
        .streamAgent(
            model: model,
            tools: [VisualizationTool(_session).tool],
            history: [],
            input: 'Show prices',
            maxIterations: 1)
        .toList();
    expect(parseReasoningContent(events.first).toolSteps.single.input, isNull);
    final step = parseReasoningContent(events.last).toolSteps.single;
    expect(step.status, 'failed');
    expect(jsonDecode(step.input!), {'text': text, 'oversize': true});
    expect(events.last.length, lessThan(1500));
  });

  testWidgets('native text is readable when disabled, rejected or unsupported',
      (tester) async {
    const answer = 'Read the original reply.';
    const alternative = 'A text alternative.';
    final tool = VisualizationTool(_session);
    final receipt = jsonEncode(tool.serializeSuccess(tool.run(_view)));
    Future<void> show(Map<String, dynamic> input,
        {String reply = '', bool failed = false}) async {
      await tester.pumpWidget(_app(Scaffold(
          body: VisualizationStepTile(
              step: ParsedToolStep(
                  name: _id,
                  status: failed ? 'failed' : 'success',
                  input: jsonEncode(input),
                  output: failed ? null : receipt),
              sessionId: _session,
              citationNumbers: const {},
              onCite: (_) => fail('Unexpected citation'),
              onDraft: (_) => fail('Unexpected draft'),
              answerText: reply))));
      await tester.pumpAndSettle();
    }

    const label = 'Read text';
    const open = 'Open visualization';
    Future<void> read(String expected, {bool view = false}) async {
      await tester.tap(find.text(view ? open : label));
      await tester.pumpAndSettle();
      expect(find.byType(VisualizationPage), findsOneWidget);
      expect(find.byType(InAppWebView), findsNothing);
      expect(find.text(expected), findsOneWidget);
      expect(find.textContaining('doNotDisplay'), findsNothing);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
    }

    await show(_view, reply: answer);
    await read(answer);
    await read(answer, view: true);
    await show({
      ..._view,
      'html': '<style>doNotDisplay</style><p>Local</p>'
          '<script>doNotDisplay()</script><span hidden>doNotDisplay</span>'
    });
    await read('Local');
    await show({..._view, 'text': alternative}, reply: answer);
    await read(alternative);
    await SessionTools(_session).setEnabled(_id, false);
    await show({..._view, 'text': alternative});
    expect(find.text(open), findsNothing);
    await read(alternative);
    await show({'text': alternative, 'oversize': true}, failed: true);
    expect(find.text(alternative), findsOneWidget);
    expect(find.textContaining('256 KiB'), findsOneWidget);
    expect(find.text(open), findsNothing);
    await SessionTools(_session).followGlobal();
    await show({..._view, 'html': '题' * 90000}, reply: answer);
    expect(find.textContaining('256 KiB'), findsOneWidget);
    expect(find.text(open), findsNothing);
    await read(answer);
    await show({'oversize': true}, failed: true);
    expect(find.textContaining('No text version'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'switching, startup timeout and both renderer exits retire the view',
      (tester) async {
    final original = InAppWebViewPlatform.instance;
    InAppWebViewPlatform.instance = _WebPlatform();
    addTearDown(() {
      if (original != null) InAppWebViewPlatform.instance = original;
    });
    final controller = _Controller();
    for (final event in ['switch', 'timeout', 'android', 'windows', 'script']) {
      await tester.pumpWidget(_app(_Viewer(key: ValueKey(event))));
      final surface = find.byType(InAppWebView);
      for (var i = 0; i < 10 && surface.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(surface, findsOneWidget, reason: event);
      final params = tester
          .widget<InAppWebView>(find.byType(InAppWebView))
          .platform
          .params;
      final settings = params.initialSettings!;
      expect(settings.allowFileAccess, isFalse);
      expect(settings.allowContentAccess, isFalse);
      expect(settings.blockNetworkLoads, isTrue);
      expect(settings.domStorageEnabled, isFalse);
      expect(settings.javaScriptBridgeEnabled, isFalse);
      for (final url in [
        'https://example.invalid/',
        'file:///private.txt',
        'content://reader/library'
      ]) {
        final response = await params.shouldInterceptRequest!(
            controller, WebResourceRequest(url: WebUri(url)));
        expect(response?.statusCode, 403);
        final navigation = await params.shouldOverrideUrlLoading!(
            controller,
            NavigationAction(
                isForMainFrame: true, request: URLRequest(url: WebUri(url))));
        expect(navigation, NavigationActionPolicy.CANCEL);
      }
      expect(find.text('Readable answer'), findsNothing);
      switch (event) {
        case 'switch':
          await tester.tap(find.text('Read text'));
        case 'timeout':
          await tester.pump(const Duration(seconds: 11));
        case 'script':
          tester.binding
              .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          params.onWebViewCreated!(controller);
          await tester.pump(const Duration(milliseconds: 400));
        case 'android':
          params.onRenderProcessGone!(
              controller, RenderProcessGoneDetail(didCrash: true));
        case 'windows':
          params.onProcessFailed!(
              controller,
              ProcessFailedDetail(
                  kind: ProcessFailedKind.RENDER_PROCESS_EXITED));
      }
      await tester.pumpAndSettle();
      expect(find.byType(InAppWebView), findsNothing);
      expect(find.text('Readable answer'), findsOneWidget);
      expect(find.textContaining('view is unavailable'),
          event == 'switch' ? findsNothing : findsOneWidget);
      params.onWebViewCreated!(controller);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Readable answer'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    }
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
