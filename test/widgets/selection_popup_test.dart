import 'package:anx_reader/utils/reader_palette.dart';
import 'dart:async';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _quote = AiReadingQuoteContext(
    selectedText: 'They exchanged a glance.', cfi: 'manual', bookId: 1);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({'translateTo': 'fr'});
    await Prefs().initPrefs();
  });
  final card = find.byKey(const ValueKey('selection-card'));
  final output = find.byKey(const ValueKey('selection-output'));
  final more = find.byKey(const ValueKey('selection-more'));

  Future<void> open(
    WidgetTester t,
    SelectionRequest request, {
    Size size = const Size(395, 850),
    double scale = 1,
    ColorScheme? scheme,
    bool autoTranslate = false,
    VoidCallback? outside,
    VoidCallback? onClose,
    Axis axis = Axis.horizontal,
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        theme: ThemeData(colorScheme: scheme),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: Scaffold(
            body: Stack(children: [
          Positioned.fill(
              child: GestureDetector(
                  behavior: HitTestBehavior.opaque, onTap: outside)),
          Positioned.fill(
              child: SelectionPopup(
                  viewport: Offset.zero & size,
                  bounds: const Rect.fromLTRB(.18, .37, .93, .49),
                  quote: _quote,
                  axis: axis,
                  autoTranslate: autoTranslate,
                  selection: ReadingSelection(
                      _quote,
                      (base, action) async => {
                            'cfi': 'paragraph',
                            'text': 'The longer paragraph.',
                            'pos': {
                              'left': .11,
                              'top': .70,
                              'right': .8,
                              'bottom': .90
                            }
                          }),
                  onClose: onClose ??
                      () => fail('Inside tap dismissed the selection'),
                  request: request))
        ]))));
    for (var i = 0; i < 10 && card.evaluate().isEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> tap(WidgetTester t, String label) async {
    await t.tap(find.text(label).first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 260));
    await t.pump();
  }

  testWidgets(
      'Translation and explanation follow all light and dark reader palettes',
      (t) async {
    for (final palette in ReaderPalette.values) {
      for (final brightness in Brightness.values) {
        final scheme =
            ReaderPalette.scheme(Color(palette.seed), brightness, oled: false);
        await t.pumpWidget(const SizedBox.shrink());
        await open(
            t,
            (mode, text, {required from, required to, contextText}) =>
                Stream.value('Sample result'),
            scheme: scheme);
        for (final name in ['翻译', '解释']) {
          await tap(t, name);
          final panel = t.widget<Container>(
              find.byKey(const ValueKey('selection-result-panel')));
          final bg = (panel.decoration! as BoxDecoration).color!;
          expect(bg, scheme.primaryContainer);
          expect(bg, isNot(scheme.surfaceContainer));
          final fg = t.widget<SelectableText>(output).style!.color!;
          final l = [bg.computeLuminance(), fg.computeLuminance()]..sort();
          expect((l.last + .05) / (l.first + .05), greaterThanOrEqualTo(4.5));
        }
      }
    }
  });

  testWidgets('More and range actions share surfaces, feedback and hit areas',
      (t) async {
    for (final brightness in Brightness.values) {
      final colors = ReaderPalette.scheme(
          Color(ReaderPalette.indigo.seed), brightness,
          oled: false);
      await t.pumpWidget(const SizedBox.shrink());
      await open(
          t,
          (mode, text, {required from, required to, contextText}) =>
              Stream.value('sample'),
          scheme: colors);
      final ranges = t.widget<Material>(
          find.byKey(const ValueKey('selection-range-actions')));
      final rangeWidth = t
          .getSize(find.byKey(const ValueKey('selection-range-actions')))
          .width;
      final word = find.widgetWithText(TextButton, '词');
      final style = t.widget<TextButton>(word).style!;
      final height = t.getSize(word).height;
      expect(height, greaterThanOrEqualTo(48));
      expect(t.getSize(more).width, greaterThanOrEqualTo(48));
      await t.tap(more);
      await t.pumpAndSettle();
      final extra = t.widget<Material>(
          find.byKey(const ValueKey('selection-extra-actions')));
      expect(extra.color, ranges.color);
      expect(
          t
              .getSize(find.byKey(const ValueKey('selection-extra-actions')))
              .width,
          rangeWidth);
      final search = find.widgetWithText(TextButton, '搜索');
      final other = t.widget<TextButton>(search).style!;
      expect(t.getSize(search).height, height);
      expect(other.minimumSize, style.minimumSize);
      expect(other.foregroundColor, style.foregroundColor);
      expect(other.overlayColor?.resolve({WidgetState.pressed}),
          style.overlayColor?.resolve({WidgetState.pressed}));
    }
  });

  test('translation is translation only and explanation uses app language', () {
    String prompt(SelectionMode mode) => selectionPrompt(mode, 'sample',
        language: 'zh-CN',
        from: LangListEnum.auto,
        to: LangListEnum.french,
        contextText: 'Only for sense',
        word: true);
    expect(
        prompt(SelectionMode.translate), contains('ONLY the translated text'));
    expect(prompt(SelectionMode.translate), contains('Français'));
    expect(prompt(SelectionMode.translate), isNot(contains('Only for sense')));
    expect(prompt(SelectionMode.explain), contains('zh-CN'));
    expect(prompt(SelectionMode.explain), contains('Only for sense'));
    expect(prompt(SelectionMode.explain), isNot(contains('Français')));
  });

  testWidgets('Back closes More, the result, then the selection', (t) async {
    var closed = 0;
    await open(
        t,
        (mode, text, {required from, required to, contextText}) =>
            Stream.value('Traduction'),
        onClose: () => closed++);
    await tap(t, '翻译');
    await t.tap(more);
    await t.pumpAndSettle();
    expect(find.text('搜索'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('搜索'), findsNothing);
    expect(find.text('Traduction'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(output, findsNothing);
    expect(card, findsOneWidget);
    expect(closed, 0);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets(
      'one toolbar controls results, inside taps stay put and outside taps reach the reader',
      (t) async {
    var taps = 0;
    final calls = <SelectionMode>[];
    await open(t, (mode, text, {required from, required to, contextText}) {
      calls.add(mode);
      return Stream.value(
          mode == SelectionMode.translate ? 'Traduction' : '这个句子写了一个动作。');
    }, outside: () => taps++);
    expect(calls, isEmpty);
    expect(t.getTopLeft(card).dy, greaterThanOrEqualTo(850 * .49 + 30));
    expect(t.getCenter(more).dx, greaterThan(t.getCenter(find.text('标记')).dx));
    await tap(t, '翻译');
    expect(find.text('译文'), findsOneWidget);
    expect(find.text('Traduction'), findsOneWidget);
    expect(find.text('就此追问'), findsOneWidget);
    await tap(t, '就此追问');
    expect(find.text('新话题'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNWidgets(2));
    await t.tap(find.text('附上选文'));
    await t.pumpAndSettle();
    expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认'))
            .onPressed,
        isNotNull);
    await t.tap(find.text('附上快查结果'));
    await t.pumpAndSettle();
    expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认'))
            .onPressed,
        isNull);
    await tap(t, '取消');
    await t.pumpAndSettle();
    expect(find.text('翻译'), findsOneWidget);
    await t.tap(output);
    await t.tapAt(t.getBottomLeft(card) + const Offset(18, -7));
    await t.pump();
    expect(taps, 0);
    await tap(t, '翻译');
    expect(calls, [SelectionMode.translate]);
    await tap(t, '解释');
    expect(find.text('这个句子写了一个动作。'), findsOneWidget);
    expect(find.text('Traduction'), findsNothing);
    expect(find.byKey(const ValueKey('selection-to')), findsNothing);
    await tap(t, '翻译');
    expect(calls, [SelectionMode.translate, SelectionMode.explain]);
    expect(find.text('Traduction'), findsOneWidget);
    await t.tap(more);
    await t.pumpAndSettle();
    expect(find.text('就此追问'), findsOneWidget);
    expect(
        find.descendant(of: card, matching: find.text('搜索')), findsOneWidget);
    expect(
        find.descendant(of: card, matching: find.text('分享')), findsOneWidget);
    expect(ModalRoute.of(t.element(card)),
        same(ModalRoute.of(t.element(find.text('搜索')))));
    expect(find.byType(PopupMenuButton<String>), findsNothing);
    expect(t.getRect(card).contains(t.getCenter(find.text('分享'))), isTrue);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('搜索'), findsNothing);
    expect(find.text('Traduction'), findsOneWidget);
    expect(taps, 0);
    await t.tap(find.byIcon(Icons.keyboard_arrow_up_rounded));
    await t.pumpAndSettle();
    expect(output, findsNothing);
    await tap(t, '段');
    expect(t.getBottomLeft(card).dy, lessThan(850 * .70));
    await t.tapAt(const Offset(2, 2));
    expect(taps, 1);
  });

  testWidgets(
      'stale translation cannot overwrite explanation; failed response can retry',
      (t) async {
    final server = StreamController<String>();
    addTearDown(() {
      server.close();
    });
    var attempts = 0;
    await open(t, (mode, text, {required from, required to, contextText}) {
      if (mode == SelectionMode.translate) return server.stream;
      attempts++;
      return attempts == 1
          ? Stream.error(StateError('private body'))
          : Stream.value('解释结果');
    }, autoTranslate: true);
    await t.pump(const Duration(milliseconds: 240));
    await tap(t, '解释');
    server.add('stale');
    await t.pump();
    expect(find.text('stale'), findsNothing);
    expect(find.textContaining('private body'), findsNothing);
    await tap(t, '重试');
    expect(find.text('解释结果'), findsOneWidget);
    expect(attempts, 2);
  });
  for (final size in [const Size(320, 620), const Size(720, 320)]) {
    testWidgets('large text and long results scroll at $size', (t) async {
      await open(
          t,
          (mode, text, {required from, required to, contextText}) =>
              Stream.value('第一句很长，这是一段较长的文字。' * 60),
          size: size,
          scale: 1.75,
          axis: size.width > size.height ? Axis.vertical : Axis.horizontal);
      await tap(t, '翻译');
      expect(output, findsOneWidget);
      await t.dragFrom(
          t.getBottomLeft(card) + const Offset(50, -28), const Offset(0, -160));
      await t.pumpAndSettle();
      expect(t.getRect(card).bottom, lessThanOrEqualTo(size.height));
      expect(t.getRect(card).top, greaterThanOrEqualTo(0));
      expect(t.takeException(), isNull);
    });
  }
}
