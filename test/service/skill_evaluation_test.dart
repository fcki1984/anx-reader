import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/skills/blind.dart' as evaluation;

// Independent expectations for the method's task, evidence and self-check.
// This catches swapped or generic methods. Only a paired run tests model choice.
const _anchors = {
  'inspection': ['preview', 'preface', 'provisional'],
  'structure': ['parts', 'transitions', 'grouping'],
  'terms': ['senses', 'definitions', 'ambiguity'],
  'argument': ['premise', 'conclusion', 'inference'],
  'comprehension': ['paraphrase', 'qualifiers', 'equivalent'],
  'critique': ['evaluate', 'objections', 'judgment'],
  'literary': ['scene', 'speaker', 'narrator'],
  'syntopical': ['works', 'each', 'consensus'],
};

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  final cases = evaluation.loadCases();
  test('160 distinct tasks have independent evidence and scoring criteria', () {
    expect(cases.length, 160);
    for (final field in ['id', 'question', 'evidence', 'criteria']) {
      final values = cases.values.map((row) => row[field] as String).toSet();
      expect(values, hasLength(160), reason: field);
      expect(values.every((v) => v.trim().isNotEmpty), isTrue);
    }
    expect(ReadingSkill.values.map((skill) => skill.name),
        unorderedEquals(_anchors.keys));
    expect(evaluation.skills, unorderedEquals(_anchors.keys));
  });

  for (final skill in ReadingSkill.values) {
    test('${skill.name} has an actionable method and 20 routing expectations',
        () {
      final tool = LoadReadingSkill();
      final catalog = jsonDecode(CompanionCatalog.skillNames) as Map;
      expect(catalog[skill.name], skill.applies);
      expect(tool.inputJsonSchema['properties']['skill']['enum'],
          unorderedEquals(_anchors.keys));
      final result = tool.run({'skill': skill.name});
      expect(result, {'skill': skill.name, 'method': skill.procedure});
      final fields = [
        skill.applies,
        skill.excludes,
        skill.sources,
        skill.steps,
        skill.check
      ];
      expect(fields.toSet(), hasLength(5));
      for (final field in fields) {
        expect(field.trim(), isNotEmpty);
        expect(result['method'], contains(field));
      }
      final cues = _anchors[skill.name]!;
      expect(skill.applies.toLowerCase(), contains(cues[0]));
      expect(skill.sources.toLowerCase(), contains(cues[1]));
      expect(skill.check.toLowerCase(), contains(cues[2]));
      expect(CompanionCatalog.skillNames, isNot(contains(skill.steps)));

      final group =
          cases.values.where((row) => row['id'].startsWith('${skill.name}-'));
      expect(group, hasLength(20));
      for (final entry in evaluation.distribution.entries) {
        expect(group.where((row) => row['type'] == entry.key),
            hasLength(entry.value),
            reason: entry.key);
      }
      for (final row in group) {
        final type = row['type'];
        expect(row.containsKey('expected'), isTrue);
        expect(row['expected'], type == 'skip' ? null : skill.name,
            reason: row['id']);
        expect(row.containsKey('previous'), type == 'correction');
        expect(row.containsKey('failure'), type == 'failure');
        if (type == 'correction') expect(row['previous'], isNotEmpty);
        if (type == 'failure') {
          expect(
              row['failure']['tool'],
              isIn([
                'book_content_search',
                'current_book_toc',
                'chapter_content_by_href'
              ]));
          expect(row['failure']['error'], isNotEmpty);
        }
      }
    });
  }

  test('local blinding preserves paired inputs and rejects invalid evaluations',
      () {
    final dir = Directory.systemTemp.createTempSync('reader-skill-evaluation-');
    addTearDown(() => dir.deleteSync(recursive: true));
    evaluation.prepare(dir);
    final runsFile = File('${dir.path}/runs.jsonl');
    final runs = evaluation.readRows(runsFile);
    expect(runs, hasLength(320));
    void write(File file, Iterable<evaluation.Row> rows) =>
        file.writeAsStringSync(rows.map(jsonEncode).join('\n'));

    // Sentinel strings verify the evaluator itself. No inference takes place.
    for (final run in runs) {
      expect(run, isNot(contains('expected')));
      expect(run, isNot(contains('criteria')));
      final expected = cases[run['id']]!['expected'];
      final enabled = run['enabled'] as bool;
      run.addAll({
        'answer': enabled ? 'sentinel-one' : 'sentinel-two',
        'model': 'fixture',
        'settings': 'fixed',
        'calls': [if (enabled && expected != null) expected],
      });
    }
    write(runsFile, runs.skip(1));
    expect(() => evaluation.blind(dir), throwsFormatException);
    for (final field in ['model', 'settings', 'question']) {
      write(runsFile, [
        {...runs.first, field: 'changed'},
        ...runs.skip(1)
      ]);
      expect(() => evaluation.blind(dir), throwsFormatException, reason: field);
    }
    final bad = runs
        .firstWhere((r) => r['enabled'] && cases[r['id']]!['expected'] == null);
    bad['calls'] = ['inspection'];
    runs.firstWhere((r) => !r['enabled'])['calls'] = ['terms'];
    write(runsFile, runs);
    evaluation.blind(dir);
    final reviewFile = File('${dir.path}/review.jsonl');
    final pairs = evaluation.readRows(reviewFile);
    expect(pairs, hasLength(160));
    expect(() => evaluation.score(dir), throwsFormatException);
    for (final pair in pairs) {
      for (final hidden in [
        'enabled',
        'model',
        'calls',
        'expected',
        'type',
        'case'
      ]) {
        expect(pair, isNot(contains(hidden)));
      }
      expect([pair['A'], pair['B']],
          unorderedEquals(['sentinel-one', 'sentinel-two']));
      for (final side in ['A', 'B']) {
        pair['score$side'] = {
          for (final dim in evaluation.dimensions)
            dim: pair[side] == 'sentinel-one' ? 2 : 1
        };
      }
      pair['winner'] = pair['A'] == 'sentinel-one' ? 'A' : 'B';
      pair['reason'] = 'fixture';
    }
    write(reviewFile, [
      {...pairs.first, 'A': 'replaced'},
      ...pairs.skip(1)
    ]);
    expect(() => evaluation.score(dir), throwsFormatException);
    write(reviewFile, pairs);
    final report = evaluation.score(dir);
    final totals = report['totals'];
    expect(totals['all']['win'], 160);
    expect(totals['all']['on.evidence'], 320);
    expect(totals['all']['off.evidence'], 160);
    expect(totals['all']['routeCorrect'], 159);
    expect(totals['all']['disabledCalls'], 1);
    expect(totals['skip']['routeCorrect'], 31);
    expect(report['routingFailures'], contains(cases[bad['id']]!['id']));
  });
}
