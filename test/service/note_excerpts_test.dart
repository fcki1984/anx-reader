import 'dart:convert';

import 'package:anx_reader/models/note_excerpts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ExcerptNote append(String id,
          {String text = '',
          String? sources,
          String body = '我同意',
          String label = '我'}) =>
      NoteExcerpts.append(text, sources, postId: id, body: body, label: label);

  test('legacy author labels are recognized only as complete unbound text', () {
    for (final label in ['AI 回复', 'AI 回覆', 'AI reply', '我', 'Me']) {
      final ai = label.startsWith('AI');
      final block = '[$label] 正文';
      for (final separator in ['\n\n', r'\n\n']) {
        final old = '手写$separator$block';
        final entry = append('new', text: old);
        expect(
            NoteExcerpts.legacyMatch(entry.text, '正文',
                ai: ai, sourcesJson: entry.sourcesJson),
            isTrue);
        expect(
            NoteExcerpts.legacyMatch(entry.text, '我同意',
                ai: false, sourcesJson: entry.sourcesJson),
            isFalse);
      }
      expect(
          NoteExcerpts.legacyMatch('$block\n\n$block', '正文', ai: ai), isFalse);
      expect(NoteExcerpts.legacyMatch(block, '正文', ai: !ai), isFalse);
      expect(NoteExcerpts.legacyMatch(block, '正', ai: ai), isFalse);
    }
  });

  test(
      'reanchor retains unique shifted blocks but not ambiguous or edited text',
      () {
    final entry = append('first', text: '🧑‍🎨 手写', body: '多段\n\n文字');
    String? move(String value) =>
        NoteExcerpts.reanchor(entry.text, entry.sourcesJson, value);
    final shifted = '😀\n${entry.text}';
    final shiftedMeta = move(shifted);
    expect(NoteExcerpts.validated(shifted, shiftedMeta), isNotNull);
    expect(NoteExcerpts.contains(shiftedMeta, 'first', '多段\n\n文字'), isTrue);
    expect(move('${entry.text}改了'), isNull);
    expect(move('${entry.text}\n\n${entry.text}'), isNull);
    expect(move(''), isNull);
    expect(
        NoteExcerpts.merge([entry, (text: shifted, sourcesJson: shiftedMeta!)]),
        isNull);
  });

  test(
      'bad offsets, changed text and corrupt source lists cannot identify a post',
      () {
    final entry = append('a');
    final decoded = jsonDecode(entry.sourcesJson) as List;
    expect(NoteExcerpts.validated('发生变化了', entry.sourcesJson), isNull);
    expect(NoteExcerpts.validated(entry.text, 'broken'), isNull);
    expect(
        NoteExcerpts.validated(
            entry.text, jsonEncode([...decoded, ...decoded])),
        isNull);
    decoded.first['end'] = 99999;
    expect(NoteExcerpts.validated(entry.text, jsonEncode(decoded)), isNull);
  });

  test('a new revision of a post is appended once and keeps the original', () {
    final a = append('a', label: 'Me');
    final b = append('a', text: a.text, sources: a.sourcesJson);
    expect(b, a);
    final c = append('a', text: b.text, sources: b.sourcesJson, body: '有疑问');
    expect(c.text, '[Me] 我同意\n\n[我] 有疑问');
    expect(NoteExcerpts.contains(c.sourcesJson, 'a', '我同意'), isTrue);
    expect(NoteExcerpts.contains(c.sourcesJson, 'a', '有疑问'), isTrue);
  });

  test('merges honor the shared prefix and the exact draft', () {
    final a = append('z', text: '草稿');
    final b = append('a', text: a.text, sources: a.sourcesJson, body: 'first');
    final c = append('b', text: a.text, sources: a.sourcesJson, body: 'second');
    final joined = NoteExcerpts.merge([b, c])!;
    expect(joined.text, '草稿\n\n[我] 我同意\n\n[我] first\n\n[我] second');
    expect(NoteExcerpts.merge([c, b]), joined);
    expect(NoteExcerpts.merge([a, append('a', text: '草稿改')]), isNull);
  });
}
