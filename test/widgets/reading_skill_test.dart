import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/widgets/ai/reading_skill_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final book = Book.mock();
  ReadingSkill read() => ReadingSkill.read(book);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });

  test('One predecessor, scoped by book, never backed up or imported',
      () async {
    final initial = read();
    await initial.adopt('First');
    await expectLater(initial.adopt('stale'), throwsStateError);
    expect(ReadingSkill.read(book.copyWith(id: 99)).active, isNull);
    expect(ReadingSkill.read(book.copyWith(filePath: 'another.epub')).active,
        isNull);
    await read().adopt('Second');
    await read().setEnabled(false);
    await read().restore();
    expect(read().active, isNull);
    expect(read().current, 'First');
    expect(read().previous, 'Second');
    await read().setEnabled(true);
    expect(read().active, 'First');
    final key = Prefs()
        .prefs
        .getKeys()
        .singleWhere((s) => s.startsWith('localReadingSkill.'));
    expect(await Prefs().buildPrefsBackupMap(), isNot(contains(key)));
    final raw = Prefs().prefs.getString(key);
    await read().remove();
    await Prefs().applyPrefsBackupMap({
      key: {'type': 'string', 'value': raw}
    });
    expect(read().active, isNull);
    await Prefs().prefs.setString(key, '{');
    expect(read().active, isNull);
    await read().adopt('Recovered');
    expect(read().active, 'Recovered');
  });

  testWidgets(
      'Only accepted reading approaches persist after closing the dialog',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 670));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prompts = <String>[];
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => ReadingSkillDialog(
                        book: book,
                        generate: (messages) {
                          prompts.add(
                              messages.map((m) => m.contentAsString).join(' '));
                          return Stream.fromIterable(
                              ['Start', 'Start with definitions']);
                        },
                      ),
                    ),
                    child: const Text('Open'),
                  ))),
    )));
    await tester.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    final l = L10n.of(tester.element(find.text('Open')));
    final fields = find.descendant(
        of: find.byType(ReadingSkillDialog), matching: find.byType(TextField));
    await tap(find.text('Open'));
    expect(prompts, isEmpty);
    await tester.enterText(fields.first, 'Focus on definitions');
    await tester.pumpAndSettle();
    await tap(find.text(l.readingSkillGenerate));
    expect(prompts.single, contains('Focus on definitions'));
    expect(read().current, isNull);
    expect(find.text('Start with definitions'), findsOneWidget);
    await tester.enterText(fields.last, 'Separate facts from interpretation');
    await tester.pumpAndSettle();
    await tap(find.text(l.readingSkillAdopt));
    expect(read().active, 'Separate facts from interpretation');
    await tap(find.text('Open'));
    await tester.enterText(fields.first, 'Please revise');
    await tester.pumpAndSettle();
    await tap(find.text(l.readingSkillGenerate));
    expect(prompts.last, contains('Separate facts from interpretation'));
    expect(read().current, 'Separate facts from interpretation');
    await tap(find.text(l.readingSkillAdopt));
    await tap(find.text('Open'));
    await tap(find.text(l.readingSkillHistory));
    await tap(find.text(l.readingSkillRestore));
    expect(read().active, 'Separate facts from interpretation');
    await tap(find.text('Open'));
    await tap(find.text(l.readingSkillEnable));
    expect(read().active, isNull);
    await tap(find.text('Open'));
    await tap(find.text(l.commonDelete));
    await tap(find.text(l.commonDelete).last);
    expect(read().current, isNull);
    expect(read().previous, isNull);
    expect(tester.takeException(), isNull);
  });
}
