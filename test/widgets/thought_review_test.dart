import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final a = HlcTimestamp(wallTimeMs: 1000, counter: 0, nodeId: 'a');
  final b = HlcTimestamp(wallTimeMs: 2000, counter: 0, nodeId: 'b');
  final c = HlcTimestamp(wallTimeMs: 3000, counter: 0, nodeId: 'c');
  test('a third writer survives a choice made before seeing their edit', () {
    final first = ThoughtVersions.initial(a, 'one');
    final second = ThoughtVersions.initial(b, 'two');
    final third = ThoughtVersions.initial(c, 'three');
    final ab = first.merge(second);
    expect(ab.conflict, second.merge(first).conflict);
    expect(ab.merge(third).conflict, third.merge(second.merge(first)).conflict);
    final choice = ab.write(
        HlcTimestamp(wallTimeMs: 4000, counter: 0, nodeId: 'a'), 'one');
    expect(choice.merge(ab).pending, isFalse);
    expect(choice.merge(third).heads.values, unorderedEquals(['one', 'three']));
    expect(
        choice.merge(third).merge(ab).conflict, third.merge(choice).conflict);
  });
  for (final deletion in [false, true]) {
    testWidgets(
        'review choices on narrow screen with larger type. Delete: $deletion',
        (tester) async {
      tester.view.physicalSize = const Size(320, 520);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final versions = ThoughtVersions.initial(a, 'one')
          .merge(ThoughtVersions.initial(b, deletion ? null : 'two'));
      final conflict = ThoughtConflict(
          BookNote(
              id: 5,
              bookId: 2,
              content: 'The selected passage',
              cfi: 'cfi',
              chapter: 'One',
              type: 'thought:v1:user:first',
              color: '777777',
              readerNote: versions.visible,
              updateTime: DateTime.now()),
          'Book',
          versions);
      ThoughtChoice? result;
      await tester.pumpWidget(MaterialApp(
          locale: const Locale('en'),
          supportedLocales: L10n.supportedLocales,
          localizationsDelegates: L10n.localizationsDelegates,
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(1.6)),
              child: child!),
          home: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                      onPressed: () async {
                        result = await showDialog<ThoughtChoice>(
                            context: context,
                            builder: (_) => ThoughtReviewDialog(
                                conflict: conflict,
                                localId: 'a',
                                names: const {'b': 'Windows'}));
                      },
                      child: const Text('open'))))));
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        final target = find.text(text).last;
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('open');
      expect(find.textContaining('Windows'), findsOneWidget);
      await tap('Review later');
      expect(result, isNull);
      await tap('open');
      if (deletion) {
        await tap('Delete');
        await tap('Cancel');
        expect(result, isNull);
        await tap('Keep this version');
        expect(result?.text, 'one');
      } else {
        await tap('Keep all as separate thoughts');
        expect(result?.keepAll, isTrue);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
