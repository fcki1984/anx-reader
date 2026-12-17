import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('default chapter split pattern', () {
    final pattern = getDefaultChapterSplitRule().buildRegExp();

    test('matches headings with trailing ASCII whitespace', () {
      expect(pattern.hasMatch('第一章 '), isTrue);
      expect(pattern.hasMatch('第二章  '), isTrue);
    });

    test('matches headings with trailing ideographic whitespace', () {
      expect(pattern.hasMatch('第三章　'), isTrue);
    });

    test('recognizes multilingual headings and keeps numbered labels intact',
        () {
      final rule = getDefaultChapterSplitRule();
      for (final heading in [
        ...rule.samples,
        '　第 １２ 章：初遇',
        '第兩百回　相逢',
        '卷三·南行',
        '第２部 起点',
        '第十二篇、归来',
        '第一节\t出发',
        '前记',
        '後記：歸途',
        'chap 3. another life',
        'Chapter one',
        'PART IV: Arrival',
        'Book 1 - Dawn of Era',
        'bk 4 - outside sample',
        'Section Ⅱ',
        'Prologue',
        'Epilogue — Home',
        '第十巻',
        'あとがき',
        '제 ３ 장: 시작',
        '제십이화',
        '프롤로그',
        'Kapitel 3',
        'Capítulo IV. El viaje',
        'Capitolo ２',
        'Часть II',
        'Глава 12',
        'Rozdział X',
      ]) {
        expect(pattern.firstMatch(heading)?.group(0), heading, reason: heading);
      }
    });

    test('does not split prose mentioning a book, part or chapter', () {
      for (final line in [
        'My book was very heavy',
        'Book a ticket for tomorrow.',
        'This chapter is unfinished',
        'Chapter titles',
        'Part of the morning was gone.',
        'He turned to Chapter IV.',
        'Introduction to algebra',
        '第二节课快结束了。',
        '他想起第二节课',
        '前言不搭后语',
        '第1章では次のように説明する。',
        '제1장에서 설명했다.',
        'Kapitel ohne Nummer',
      ]) {
        expect(pattern.hasMatch(line), isFalse, reason: line);
      }
    });

    test('a standalone label cannot consume a number on the next TXT line', () {
      const content = 'Book\r\n2 people arrived.\r\n第一章\n正文\n'
          'Part\nII\n第\n十二章\nChap. 3\nMy book was very heavy\n後記';
      expect(pattern.allMatches(content).map((m) => m.group(0)),
          ['第一章', 'Chap. 3', '後記']);
    });
  });
}
