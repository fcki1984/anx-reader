import 'package:anx_reader/models/chapter_split_rule.dart';

const String kDefaultChapterSplitRuleId = 'default_chapter_rule';

// Foliate tests one normalized block at a time. TXT runs the same expression
// over the whole file, so spaces around a number must never consume a newline.
const _space = r'[ \t\u00a0　]';
const _number = r'[0-9０-９一二三四五六七八九十零〇百千万萬两兩壹貳贰參叁肆伍陸陆柒捌玖拾佰仟]+';
const _eastAsian =
    '第$_space*$_number$_space*[章卷巻回节節部篇编編话話幕]|[卷巻]$_space*$_number|'
    r'[上中下][卷巻篇部]|序章?|序言|序幕|前言|前[记記]|楔子|引子|引言|导言|導言|'
    r'[后後][记記]|尾[声聲]|[终終]章|跋|附[录錄]|'
    r'まえがき|あとがき|プロローグ|エピローグ|'
    '(?:제$_space*)?[0-9０-９일이삼사오육칠팔구십백천]+$_space*[장절부권화]|'
    r'프롤로그|에필로그|머리말|맺음말';
const _western = r'chap(?:ter)?\.?|ch\.|vol(?:ume)?\.?|book|bk\.?|part|section|'
    r'chapitre|partie|livre|tome|kapitel|teil|band|buch|'
    r'cap[ií]tulo|capitolo|parte|libro|livro|глава|часть|том|книга|hoofdstuk|rozdział';
const _westernNumber =
    r'[0-9０-９]+|[ivxlcdm]{1,15}|[Ⅰ-Ⅻⅰ-ⅻ]+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve';
const _mixedHeadings =
    '^$_space*(?:(?:$_eastAsian|(?:$_western)$_space*(?:$_westernNumber))'
    r'(?:[ \t\u00a0　：:、.．·—–-].*)?|'
    r'(?:prologue|epilogue|foreword|preface|introduction|afterword)'
    '$_space*(?:[:：—–-].*)?)'
    r'$';

final List<ChapterSplitRule> builtinChapterSplitRules = [
  ChapterSplitRule(
    id: kDefaultChapterSplitRuleId,
    name: 'Default (mixed languages)',
    pattern: _mixedHeadings,
    samples: [
      '第一章 起始之地',
      '第１２節：歸途',
      '楔子',
      'Chap. IV — The Journey',
      'Vol.2 A new world',
      '第３話　旅立ち',
      '제2장 출발',
      'Chapitre XII',
    ],
    isBuiltin: true,
    caseSensitive: false,
    multiLine: true,
  ),
  ChapterSplitRule(
    id: 'cn_only_numeric',
    name: 'Chinese (第X章)',
    pattern: r'^\s*第[一二三四五六七八九十零〇百千万两0123456789]+章(?:[ ：:.-].*)?$',
    samples: [
      '第一章 少年出山',
      '第二十章 ：终极之战',
      '第3章- 遗失的记忆',
      '第四卷 序章',
    ],
    isBuiltin: true,
    caseSensitive: false,
    multiLine: true,
  ),
  ChapterSplitRule(
    id: 'cn_sections',
    name: 'Chinese (节, 回, 篇)',
    pattern: r'^[ 　\t]*第[一二三四五六七八九十零〇百千万萬两兩0-9０-９]+[节節回篇](?:[ 　\t：:.、—-].*)?$',
    samples: [
      '第一节 出发',
      '第十二回　故人相见',
      '第３篇：归途',
      '他想起第二节课',
    ],
    isBuiltin: true,
  ),
  ChapterSplitRule(
    id: 'en_chapter_number',
    name: 'English (Chapter N)',
    pattern: r'^\s*chapter\s+\d+(?:[ .:-].*)?$',
    samples: [
      'Chapter 1: Beginning',
      'chapter 23 - A twist',
      'CHAPTER 99. Finale',
      'chapter one',
    ],
    isBuiltin: true,
    caseSensitive: false,
    multiLine: true,
  ),
  ChapterSplitRule(
    id: 'en_volume_number',
    name: 'English (Volume/Book)',
    pattern: r'^\s*(volume|book)\s+\d+(?:[ .:-].*)?$',
    samples: [
      'Volume 1: Arrival',
      'Book 2 - Secrets',
      'volume 03 introduction',
      'vol. 4',
    ],
    isBuiltin: true,
    caseSensitive: false,
    multiLine: true,
  ),
];

ChapterSplitRule getDefaultChapterSplitRule() {
  return builtinChapterSplitRules.firstWhere(
    (rule) => rule.id == kDefaultChapterSplitRuleId,
  );
}

ChapterSplitRule? findBuiltinChapterSplitRuleById(String id) {
  try {
    return builtinChapterSplitRules.firstWhere((rule) => rule.id == id);
  } catch (_) {
    return null;
  }
}
