import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('literal, captures and deletion preserve UTF-16 boundaries in sequence',
      () async {
    final edits = await replaceForDisplay([
      '😀插播 A.12',
      '短句'
    ], const [
      TextReplacement('插播 ', '', book: 'book'),
      TextReplacement('A.', '卷', book: 'book'),
      TextReplacement(r'卷(\d+)', r'第$1卷', book: 'book', regex: true),
      TextReplacement('短句', 'x', book: 'book', enabled: false),
    ]);
    expect(edits.keys, [0]);
    expect(edits[0]!.text, '😀第12卷');
    expect(edits[0]!.count, 3);
    expect(edits[0]!.passes, [
      [2, 5, 2, 2],
      [2, 4, 2, 3],
      [2, 5, 2, 6]
    ]);
  });
  test('no HTML parsing, no nested literal interpolation, sparse updates',
      () async {
    final changes = await replaceForDisplay(
        ['a.b', 'acb'], const [TextReplacement('a.b', r'<img>$1', book: null)]);
    expect(changes[0]?.text, r'<img>$1');
    expect(changes.length, 1);
  });
  test('worker rejects bad expressions and invalid group references', () async {
    for (final expression in ['[', 'x']) {
      await expectLater(
          replaceForDisplay(['x'],
              [TextReplacement(expression, r'$3', book: null, regex: true)]),
          throwsFormatException);
    }
  });
  test('disabled rules, local scope and global target survive a restart',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await TextReplacement.save(const [
      TextReplacement('source', '', book: 'A', enabled: false),
      TextReplacement('word', 'term', book: null, translation: true),
    ]);
    final rules = TextReplacement.load();
    expect(rules[0].appliesTo('A'), isTrue);
    expect(rules[0].appliesTo('B'), isFalse);
    expect(rules[0].enabled, isFalse);
    expect(rules[1].translation, isTrue);
    expect(rules[1].appliesTo('B'), isTrue);
  });
  test('priority stays local across reordered, edited and new cloud rules',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    const first = TextReplacement('甲', '乙', id: 'a', book: null);
    const second = TextReplacement('乙', '丙', id: 'b', book: null);
    const kind = ReadingData.replacements;
    const store = ReadingDataStore();
    Future<String> shown() async =>
        (await replaceForDisplay(['甲'], TextReplacement.load()))[0]!.text;
    await TextReplacement.save([first, second]);
    final before = store.readPreferences(kind);
    expect(await shown(), '丙');
    await TextReplacement.save([second, first]);
    expect(await shown(), '乙');
    expect(store.readPreferences(kind), equals(before));
    for (final entry in before.entries) {
      kind.validate(entry.key, entry.value);
      expect((jsonDecode(entry.value) as Map).keys,
          unorderedEquals(['find', 'replacement', 'book', 'regex', 'translation']));
    }

    await store.apply(kind, {
      'a': before['a']!.replaceFirst('乙', '丁'),
      'c': before['a'],
      'b': before['b'],
    }, () {});
    final loaded = TextReplacement.load();
    expect(loaded.map((rule) => rule.id), ['b', 'a', 'c']);
    expect(loaded.map((rule) => rule.enabled), [true, true, false]);
    expect(await shown(), '丁');
  });
}
