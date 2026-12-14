import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/widgets/reading_page/translation_button.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('toolbar switches, chooses and resumes at phone width',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final session = EpubTranslationSession(1);
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    double? position;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: StatefulBuilder(
          builder: (context, redraw) => Scaffold(
                appBar: AppBar(
                    leading: const BackButton(),
                    title: const Text('Book'),
                    actions: [
                      ReaderTranslationButton(
                          book: Book.mock(),
                          session: session,
                          onChanged: ({bool resetCache = false}) =>
                              redraw(() {})),
                      const SizedBox(width: 96),
                    ]),
                bottomNavigationBar: ReaderProgressBar(
                    chapter:
                        'A very long chapter name that should not overflow',
                    progress: .5,
                    onPrevious: () {},
                    onNext: () {},
                    onSeek: (v) => position = v),
              )),
    ));
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tester.pumpAndSettle();
    final go = find.byKey(const ValueKey('reader-translate'));
    await tap(find.byKey(const ValueKey('reader-translate-options')));
    await tap(find.byType(ChoiceChip).at(1));
    expect(session.active, isFalse);
    await tap(find.byType(CloseButton));
    await tap(go);
    expect(session.mode, TranslationModeEnum.sentence);
    await tap(go);
    expect(session.active, isFalse);
    await tap(go);
    expect(session.mode, TranslationModeEnum.sentence);
    await tap(find.byKey(const ValueKey('reader-translate-options')));
    await tap(find.byType(ChoiceChip).last);
    expect(session.mode, TranslationModeEnum.parallel);
    expect(find.textContaining('Tap a sentence'), findsOneWidget);
    await tap(find.byType(CloseButton));
    await tap(go);
    expect(session.active, isFalse);
    await tap(go);
    expect(session.mode, TranslationModeEnum.parallel);
    await tester.drag(find.byType(Slider), const Offset(32, 0));
    await tester.pumpAndSettle();
    expect(position, greaterThan(.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'automatic AI resume requires explicit confirmation for this book',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders([
      AiProvider(
          id: 'fake',
          title: 'Example service',
          url: 'https://example.test/v1',
          protocol: AiProtocol.responses,
          model: 'one',
          models: const ['one'],
          apiKeys: const [AiApiKey(id: 'k', key: 'test-only')]),
    ]);
    Prefs().selectedAiService = 'fake';
    Prefs().fullTextTranslateService = TranslateService.ai;
    final session = EpubTranslationSession(1);
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
          body: ReaderTranslationButton(
        book: Book.mock(),
        session: session,
        onChanged: ({bool resetCache = false}) {},
      )),
    ));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(ReaderTranslationButton)));
    Future<void> tap(Finder f) async {
      if (f.evaluate().isEmpty) {
        await tester.scrollUntilVisible(f, 140,
            scrollable: find.byType(Scrollable).first);
      }
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tap(find.byKey(const ValueKey('reader-translate-options')));
    await tap(find.text(l.readerTranslateAuto));
    expect(find.textContaining('example.test'), findsOneWidget);
    await tap(find.text(l.commonCancel));
    expect(session.resume, TranslationResume.manual);
    await tap(find.text(l.readerTranslateAuto));
    await tap(find.text(l.commonConfirm));
    expect(session.resume, TranslationResume.automatic);
    expect(session.running, isFalse);
    await tester.drag(find.byType(ListView), const Offset(0, 620));
    await tester.pumpAndSettle();
    await tap(find.text(l.readerTranslateStart));
    expect(EpubTranslationSession(1).running, isTrue);
    expect(EpubTranslationSession(2).running, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone quick row remembers a split without starting translation',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final session = EpubTranslationSession(1);
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: StatefulBuilder(
          builder: (context, redraw) => Scaffold(
                bottomNavigationBar: ReaderTranslationButton(
                    book: Book.mock(),
                    session: session,
                    quickRow: true,
                    onChanged: ({bool resetCache = false}) => redraw(() {})),
              )),
    ));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(ReaderTranslationButton)));
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    final go = find.byKey(const ValueKey('reader-translate'));
    final settings = find.byKey(const ValueKey('reader-translate-options'));
    final split = find.byKey(const ValueKey('reader-stacked'));
    await tap(settings);
    await tap(find.byType(ChoiceChip).last);
    await tap(split);
    expect(session.stacked, isTrue);
    expect(session.active, isFalse);
    expect(EpubTranslationSession(1).stacked, isTrue);
    expect(EpubTranslationSession(2).stacked, isFalse);
    await tester.drag(find.byType(ListView), const Offset(0, 600));
    await tester.pumpAndSettle();
    await tap(find.byType(CloseButton));
    expect(find.text(l.parallelStackedShort), findsOneWidget);
    await tap(go);
    expect(session.mode, TranslationModeEnum.parallel);
    await tap(settings);
    await tap(split);
    expect(session.stacked, isFalse);
    await tap(split);
    await tap(find.text(l.commonCancel));
    expect(session.stacked, isFalse);
    await tap(split);
    await tap(find.text(l.commonConfirm));
    expect(session.stacked, isTrue);
    await tester.drag(find.byType(ListView), const Offset(0, 600));
    await tester.pumpAndSettle();
    await tap(find.byType(CloseButton));
    await tap(go);
    expect(session.active, isFalse);
    await session.reset();
    expect(EpubTranslationSession(1).stacked, isFalse);
    expect(tester.takeException(), isNull);
  });
}
