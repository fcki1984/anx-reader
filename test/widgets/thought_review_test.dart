import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/thought_thread.dart';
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
  testWidgets(
      'long replies retain their own floor, sources and exact deletion preview',
      (tester) async {
    tester.view.physicalSize = const Size(320, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final first = 'A separate edit. ' * 45;
    final second = 'Another long edit. ' * 45;
    final prior = ThoughtVersions.initial(
        const HlcTimestamp(wallTimeMs: 100, counter: 0, nodeId: 'original'),
        'Superseded text');
    final versions = prior
        .write(a, first)
        .merge(prior.write(b, second))
        .merge(prior.write(c, null))
        .merge(prior.write(
            const HlcTimestamp(wallTimeMs: 4000, counter: 0, nodeId: 'd'),
            first));
    BookNote post(int id, String type, String body) => BookNote(
        id: id,
        bookId: 2,
        content: 'Selected passage',
        cfi: 'anchor',
        chapter: 'Two',
        type: 'thought:v1:$type',
        readerNote: body,
        color: '777777',
        updateTime: DateTime.utc(2025, 1, id));
    final note = post(4, 'ai:reply:parent', versions.visible!);
    final row = ThoughtThread([
      note,
      post(1, 'user:earlier', 'Earlier'),
      post(3, 'user:other:parent', 'Older reply'),
      post(2, 'user:parent', 'Parent'),
    ]).visible({}).last;
    expect(row.number, '2-2');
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
                              conflict: ThoughtConflict(note, 'Book', versions),
                              row: row,
                              localId: 'a',
                              names: const {'b': 'Tablet', 'd': 'Tablet'}));
                    },
                    child: const Text('open'))))));
    await tester.pumpAndSettle();
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap(find.text('open'));
    final t = L10n.of(tester.element(find.byType(ThoughtReviewDialog)));
    final postLabel = '2-2 · ${t.thoughtAI}';
    expect(find.text(postLabel), findsNWidgets(3));
    expect(find.text('$postLabel · Tablet · d · ${t.thoughtThisDevice}'),
        findsOneWidget);
    expect(find.text('$postLabel · Tablet · b'), findsOneWidget);
    expect(find.textContaining('${t.thoughtOtherDevice} · c'), findsOneWidget);
    expect(find.text(t.thoughtDeleted), findsOneWidget);
    expect(find.text(first), findsOneWidget);
    expect(find.text(second), findsOneWidget);
    expect(find.text(t.thoughtKeep), findsNWidgets(2));
    await tap(find.text(t.commonDelete));
    final preview = find.byType(AlertDialog);
    Finder inPreview(String value) =>
        find.descendant(of: preview, matching: find.text(value));
    expect(inPreview(t.thoughtConfirmDelete), findsOneWidget);
    expect(inPreview(first), findsOneWidget);
    expect(inPreview(second), findsOneWidget);
    expect(inPreview(postLabel), findsNWidgets(2));
    expect(inPreview('Selected passage'), findsNothing);
    expect(inPreview('Superseded text'), findsNothing);
    expect(inPreview(t.thoughtDeleted), findsNothing);
    await tap(inPreview(t.commonDelete));
    expect(result, (text: null, keepAll: false, revision: c));
    expect(tester.takeException(), isNull);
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
      expect(find.textContaining('Windows'), findsWidgets);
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
