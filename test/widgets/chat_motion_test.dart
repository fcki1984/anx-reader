import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/widgets/ai/chat_scroll.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiChatHistoryEntry _entry(String title, int rounds) => AiChatHistoryEntry(
      id: title,
      customTitle: title,
      serviceId: 'offline',
      model: 'test',
      createdAt: 1,
      updatedAt: 1,
      completed: true,
      messages: [
        for (var i = 0; i < rounds; i++) ...[
          ChatMessage.humanText('Question $i'),
          ChatMessage.ai('**Answer $i** [1]'),
        ]
      ],
      evidence: {
        for (var i = 0; i < rounds; i++)
          2 * i + 1: BookEvidence(scope: 'read', citations: [
            BookCitation.match(
                1,
                BookPassage(
                    text: 'Answer $i',
                    chapter: 'Log $i',
                    locator: 'epubcfi(/6/2!/4/2/1:$i)'),
                'Answer')
          ])
      },
    );

final _long = _entry('Voyage', 200);
final _aside = _entry('Aside', 10);

class _History extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _History() : super(AsyncData([_long, _aside]));
  @override
  AiChatHistoryEntry? findById(String id) =>
      state.requireValue.where((entry) => entry.id == id).firstOrNull;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<ProviderContainer> _show(WidgetTester t,
    {Future<Uint8List?> Function()? capture}) async {
  await t.binding.setSurfaceSize(const Size(430, 920));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History()),
        conversationBooksProvider
            .overrideWith((ref) async => ConversationBooks([])),
      ],
      child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: AiChatStream(onCaptureCurrentPage: capture))));
  await t.pumpAndSettle();
  final scope = ProviderScope.containerOf(t.element(find.byType(AiChatStream)));
  scope.read(aiChatProvider.notifier).loadHistoryEntry(_long);
  await t.pumpAndSettle();
  return scope;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testDocumentsPathOverride = '/unused';
    addTearDown(() {
      testDocumentsPathOverride = null;
      ChatMeasurement.onSample = null;
    });
  });
  const route = AiRoute(providerId: 'offline', model: 'test');
  List<ChatMessage> part(String text) => [
        ..._long.messages,
        ChatMessage.humanText('Continue'),
        ChatMessage.ai(text),
      ];

  testWidgets(
      'reduced motion opens the local drawer at its destination and back only closes it',
      (t) async {
    final scope = await _show(t);
    final chat = scope.read(aiChatProvider.notifier);
    final toggle = t.binding.platformDispatcher;
    addTearDown(toggle.clearAccessibilityFeaturesTestValue);
    toggle.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    await t.pump();
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pump();
    expect(t.getTopLeft(find.byType(ConversationDrawer)).dx, 0);
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.byType(ConversationDrawer), findsNothing);
    expect(chat.currentSessionId, _long.id);
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pump();
    await t.tap(find.text(_aside.id));
    await t.pump();
    expect(chat.currentSessionId, _aside.id);
    expect(find.byType(ConversationDrawer), findsNothing);
    toggle.clearAccessibilityFeaturesTestValue();
    await t.pumpAndSettle();
    var shells = 0;
    var rows = 0;
    ChatMeasurement.onSample = (event, {index, length, bytes, micros}) {
      if (event == 'shell') shells++;
      if (event == 'row') rows++;
    };
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getTopLeft(find.byType(ConversationDrawer)).dx, lessThan(0));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.byType(ConversationDrawer)).dx, 0);
    expect(shells, 0);
    expect(rows, 0);
  });

  testWidgets('a split pane can shrink and reopen with a quote and keyboard',
      (t) async {
    final scope = await _show(t, capture: () async => null);
    final chat = scope.read(aiChatProvider.notifier);
    final view = t.state<AiChatStreamState>(find.byType(AiChatStream));
    view.setQuoteContext(const AiReadingQuoteContext(selectedText: 'My quote'));
    await t.enterText(find.byType(TextField), 'First line\nSecond line');
    await t.pumpAndSettle();
    addTearDown(t.view.resetViewInsets);
    for (final (height, inset) in [
      (400, 0),
      (400, 120),
      (290, 100),
      (400, 0),
      (800, 0)
    ]) {
      await t.binding.setSurfaceSize(Size(240, height.toDouble()));
      t.view.viewInsets =
          FakeViewPadding(bottom: inset * t.view.devicePixelRatio);
      await t.pump(const Duration(milliseconds: 16));
      expect(t.takeException(), isNull);
      expect(view.inputController.text, 'First line\nSecond line');
      expect(chat.currentSessionId, _long.id);
      expect(find.text('My quote'), findsOneWidget);
    }
    await t.pumpAndSettle();
  });

  testWidgets(
      'one update per frame, newest text survives stop, switching and completion',
      (t) async {
    final scope = await _show(t);
    final chat = scope.read(aiChatProvider.notifier);
    final stream = StreamController<List<ChatMessage>>();
    final job = chat.startReply(stream.stream, route);
    stream.add(part('First'));
    await t.idle();
    await t.pump();
    expect(find.text('First', findRichText: true), findsOneWidget);
    var updates = 0;
    var rows = 0;
    var shells = 0;
    final listener = scope.listen(aiChatProvider, (_, next) {
      updates++;
    });
    ChatMeasurement.onSample = (event, {index, length, bytes, micros}) {
      if (event == 'row') rows++;
      if (event == 'shell') shells++;
    };
    for (final ms in [8, 16, 41, 8]) {
      for (var i = 0; i < 100; i++) {
        stream.add(part('Burst $ms · $i'));
      }
      await t.idle();
      await t.pump(Duration(milliseconds: ms));
      expect(find.text('Burst $ms · 99', findRichText: true), findsOneWidget);
    }
    debugPrint(
        '400 chunks, 4 frames, $updates updates, $rows rows, $shells shells');
    expect(rows, 4);
    expect(shells, 0);
    listener.close();
    stream.add(part('Before switch'));
    await t.idle();
    chat.loadHistoryEntry(_aside);
    await t.pump();
    expect(scope.read(aiChatProvider).requireValue, _aside.messages);
    chat.loadHistoryEntry(_long);
    expect(scope.read(aiChatProvider).requireValue.last.contentAsString,
        'Before switch');
    stream.add(part('Last'));
    await t.idle();
    chat.stopReply();
    await stream.close();
    await job;
    await t.pumpAndSettle();
    expect(
        scope.read(aiChatProvider).requireValue.last.contentAsString, 'Last');
    expect(updates, 4);
  });

  testWidgets(
      'old messages stay at the same screen y during growth, keyboard and final actions',
      (t) async {
    final scope = await _show(t);
    final chat = scope.read(aiChatProvider.notifier);
    final stream = StreamController<List<ChatMessage>>();
    final job = chat.startReply(stream.stream, route);
    stream.add(part('First'));
    await t.pumpAndSettle();
    final list = t.widget<ListView>(find.byType(ListView)).controller!;
    expect(list.offset, 0);
    expect(find.byType(BookEvidenceView), findsWidgets);
    expect(find.text('Question 0'), findsNothing);
    list.jumpTo(145);
    await t.pumpAndSettle();
    final marker = find.byKey(const ValueKey('user-bubble-398'));
    double y() => t.getTopLeft(marker).dy;
    final original = y();
    final samples = <double>[];
    addTearDown(t.view.resetViewInsets);
    for (final (i, inset) in [0, 48, 100, 64, 0].indexed) {
      stream.add(part('First\n\n${'More words ' * (6 * (i + 1))}'));
      t.view.viewInsets =
          FakeViewPadding(bottom: inset * t.view.devicePixelRatio);
      await t.idle();
      await t.pump(Duration(milliseconds: [8, 16, 35, 16, 8][i]));
      samples.add(y() - original);
    }
    await stream.close();
    await job;
    await t.pumpAndSettle();
    samples.add(y() - original);
    debugPrint('Reading anchor displacement: $samples');
    expect(samples, everyElement(closeTo(0, 1)));
    await t.tap(find.byIcon(Icons.arrow_downward));
    await t.pumpAndSettle();
    expect(list.offset, 0);
  });

  testWidgets(
      'opening a book and changing session isolates drafts and late screenshots',
      (t) async {
    final capture = Completer<Uint8List?>();
    final scope = await _show(t, capture: () => capture.future);
    final chat = scope.read(aiChatProvider.notifier);
    final view = t.state<AiChatStreamState>(find.byType(AiChatStream));
    view.inputController.text = 'Private draft';
    view.setQuoteContext(const AiReadingQuoteContext(selectedText: 'My quote'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.screenshot_outlined));
    chat.clear();
    chat.loadHistoryEntry(_aside);
    await t.pumpAndSettle();
    expect(view.inputController.text, isEmpty);
    expect(find.text('My quote'), findsNothing);
    capture.complete(Uint8List.fromList([0]));
    await t.pump();
    expect(find.byWidgetPredicate((w) => w is Image && w.image is MemoryImage),
        findsNothing);
    chat.loadHistoryEntry(_long);
    await t.pumpAndSettle();
    expect(view.inputController.text, 'Private draft');
    expect(find.text('My quote'), findsOneWidget);
  });

  testWidgets(
      'animated drawer open and close do not rebuild chat shell or rows',
      (t) async {
    await _show(t);
    var shells = 0;
    var rows = 0;
    ChatMeasurement.onSample = (event, {index, length, bytes, micros}) {
      if (event == 'shell') shells++;
      if (event == 'row') rows++;
    };
    await t.tap(find.byIcon(Icons.forum_outlined).first);
    await t.pumpAndSettle();
    expect(find.byType(ConversationDrawer), findsOneWidget);
    expect(shells, 0);
    expect(rows, 0);
    await t.tapAt(const Offset(400, 300));
    await t.pumpAndSettle();
    expect(find.byType(ConversationDrawer), findsNothing);
    expect(shells, 0);
    expect(rows, 0);
  });

  testWidgets(
      'desktop composer avoids extra repaint boundaries when fitting and scrolls when short',
      (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await _show(t, capture: () async => null);
    final view = t.state<AiChatStreamState>(find.byType(AiChatStream));
    view.inputController.text = 'Unsent';
    await t.pumpAndSettle();

    // The composer's rounded container must not be trapped inside extra
    // Scrollbar / SingleChildViewport RepaintBoundary layers when it fits.
    Layer? findClip(Layer? node) {
      if (node == null) return null;
      if (node is ClipRSuperellipseLayer) return node;
      if (node is ContainerLayer) {
        for (var c = node.firstChild; c != null; c = c.nextSibling) {
          final hit = findClip(c);
          if (hit != null) return hit;
        }
      }
      return null;
    }

    final clip = findClip(t.binding.renderViews.first.debugLayer);
    expect(clip, isNotNull);
    for (Layer? ancestor = clip!.parent;
        ancestor != null;
        ancestor = ancestor.parent) {
      final creator = ancestor.debugCreator?.toString() ?? '';
      expect(creator, isNot(contains('_MaterialScrollbar')));
      expect(creator, isNot(contains('_SingleChildViewport')));
      expect(creator, isNot(contains('_ComposerViewport')));
    }

    // Shrinking the pane below the composer's natural height enables smooth
    // scrolling without losing draft text or hit-testing.
    view.setQuoteContext(const AiReadingQuoteContext(
        selectedText: 'First line of quote\nSecond line\nThird line'));
    await t.enterText(
        find.byType(TextField), 'Line 1\nLine 2\nLine 3\nLine 4\nLine 5');
    await t.pumpAndSettle();
    addTearDown(t.view.resetViewInsets);
    await t.binding.setSurfaceSize(const Size(260, 260));
    t.view.viewInsets =
        FakeViewPadding(bottom: 100 * t.view.devicePixelRatio);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final composerScrollable = find.descendant(
      of: find.byType(ComposerScrollView),
      matching: find.byType(Scrollable),
    );
    final state = t.state<ScrollableState>(composerScrollable.first);
    expect(state.position.maxScrollExtent, greaterThan(0));
    await t.drag(find.byType(ComposerScrollView), const Offset(0, 80));
    await t.pumpAndSettle();
    expect(state.position.pixels, greaterThan(0));
    expect(view.inputController.text, 'Line 1\nLine 2\nLine 3\nLine 4\nLine 5');
  });

  testWidgets(
      'dragging ComposerScrollView inside ReaderPanel does not fold panel or unfocus editor',
      (t) async {
    await t.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    addTearDown(t.view.resetViewInsets);
    var overscrolls = 0;
    await t.pumpWidget(ProviderScope(
      overrides: [
        aiHistoryProvider.overrideWith((ref) => _History()),
        conversationBooksProvider
            .overrideWith((ref) async => ConversationBooks([])),
      ],
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: Align(
            alignment: Alignment.bottomCenter,
            child: NotificationListener<OverscrollNotification>(
              onNotification: (n) {
                if (n.context
                        ?.findAncestorWidgetOfExactType<ComposerScrollView>() !=
                    null) {
                  overscrolls++;
                }
                return false;
              },
              child: ReaderPanel(
                initial: .62,
                startExpanded: true,
                avoidKeyboard: false,
                child: const AiChatStream(),
              ),
            ),
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();
    final scope =
        ProviderScope.containerOf(t.element(find.byType(AiChatStream)));
    scope.read(aiChatProvider.notifier).loadHistoryEntry(_long);
    await t.pumpAndSettle();
    final view = t.state<AiChatStreamState>(find.byType(AiChatStream));
    view.setQuoteContext(const AiReadingQuoteContext(
        selectedText: 'First line\nSecond line\nThird line'));
    await t.enterText(
        find.byType(TextField), 'Line 1\nLine 2\nLine 3\nLine 4\nLine 5');
    // Shrink AiChatStream's body via keyboard insets while keeping ReaderPanel
    // tall (> minimumHeight) so _onScroll is active and ComposerScrollView
    // genuinely overflows.
    t.view.viewInsets =
        FakeViewPadding(bottom: 500 * t.view.devicePixelRatio);
    await t.pumpAndSettle();
    final editable = t.widget<EditableText>(find.byType(EditableText));
    expect(editable.focusNode.hasFocus, isTrue);
    final composerScrollable = find.descendant(
      of: find.byType(ComposerScrollView),
      matching: find.byType(Scrollable),
    );
    final scrollState = t.state<ScrollableState>(composerScrollable.first);
    expect(scrollState.position.maxScrollExtent, greaterThan(0));
    final initialHeight = t.getSize(find.byType(AiChatStream)).height;

    // Scroll ComposerScrollView to its top extent first, then drag downward
    // from the non-EditableText quote card so ComposerScrollView emits a
    // genuine OverscrollNotification that reaches ReaderPanel._onScroll.
    scrollState.position.jumpTo(scrollState.position.maxScrollExtent);
    await t.pumpAndSettle();
    final quotePoint = t.getCenter(find.text('First line\nSecond line\nThird line'));
    await t.dragFrom(quotePoint, const Offset(0, 180));
    await t.pumpAndSettle();
    expect(overscrolls, greaterThan(0));
    expect(t.getSize(find.byType(AiChatStream)).height,
        closeTo(initialHeight, 1));
    expect(editable.focusNode.hasFocus, isTrue);
  });
}
