import 'dart:convert';
import 'dart:io';
import 'package:charset/charset.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'create_epub.dart';
import 'section.dart';

part 'file_text.dart';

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
const mixedChapterHeadings =
    '^$_space*(?:(?:$_eastAsian|(?:$_western)$_space*(?:$_westernNumber))'
    r'(?:[ \t\u00a0　：:、.．·—–-].*)?|'
    r'(?:prologue|epilogue|foreword|preface|introduction|afterword)'
    '$_space*(?:[:：—–-].*)?)'
    r'$';

bool _checkGarbled(String content) {
  final garbledPattern = RegExp(
      r'Õ|Ê|�|Ç|³|¾|Ð|Ó|Î|Á|É|�|Ã|Ä|Å|Æ|Ë|Ì|Í|Ï|Ò|Ó|Ô|Õ|Ö|Ù|Ú|Û|Ü|Ý|à|á|â|ã|ä|å|æ|è|é|ê|ë|ì|í|î|ï|ð|ñ|ò|ó|ô|õ|ö|ù|ú|û|ü|ý|ÿ|\x00-\x1F\x7F|｡｢｣､･ｦｧｨｩｪｫｬｭｮｯｰｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎﾏﾐﾑﾒﾓﾔﾕﾖﾗﾘﾙﾚﾛﾜﾝ|€|�');
  final sampleContent =
      content.length > 500 ? content.substring(0, 500) : content;

  final matches = garbledPattern.allMatches(sampleContent);

  final garbledCount = matches.length;

  return garbledCount / sampleContent.length > 20 / 500;
}

String decodeBookText(List<int> bytes) {
  // A BOM is unambiguous. UTF-32LE begins with the UTF-16LE marker,
  // and a permissive legacy decoder can otherwise accept both as text.
  if (hasUtf32Bom(bytes)) return utf32.decode(bytes);
  if (hasUtf16Bom(bytes)) return utf16.decode(bytes);
  try {
    final text = utf8.decode(bytes);
    if (!text.contains('\x00')) return text;
  } on FormatException {
    // Continue with the legacy decoders.
  }
  final decoder = {
    'gbk': gbk.decode,
    'latin1': latin1.decode,
    'utf16': utf16.decode,
    'utf32': utf32.decode,
  };

  for (final entry in decoder.entries) {
    try {
      final content = entry.value(bytes);
      if (!_checkGarbled(content)) {
        return content;
      }
    } on Object {
      // Continue with the next legacy decoder.
    }
  }

  throw const FormatException('Unsupported text encoding');
}

String _normalizeLineBreaks(String input) {
  return input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
}

List<Section> _buildSectionsFromMatches({
  required String content,
  required List<RegExpMatch> matches,
  required String fallbackTitle,
}) {
  final sections = <Section>[];
  const singleLevel = 1;

  final firstMatch = matches.first;
  if (firstMatch.start > 0) {
    final intro = content.substring(0, firstMatch.start).trim();
    if (intro.isNotEmpty) {
      sections.add(Section('', intro, singleLevel));
    }
  }

  for (var i = 0; i < matches.length; i++) {
    final match = matches[i];
    final title = match.group(0)?.trim() ?? 'Chapter ${i + 1}';

    final startPos = match.end;
    final endPos =
        i < matches.length - 1 ? matches[i + 1].start : content.length;

    final rawBody = content.substring(startPos, endPos);
    final body = rawBody.trim();

    sections.add(Section(title, body, singleLevel));
  }

  if (sections.isEmpty) {
    sections.add(Section(fallbackTitle, content.trim(), singleLevel));
  }

  return sections;
}

List<Section> _fallbackChunking(String filename, String content) {
  final sections = <Section>[];
  const singleLevel = 1;
  if (content.length <= 20000) {
    sections.add(Section(filename, content.trim(), singleLevel));
    return sections;
  }

  var startIndex = 0;
  while (startIndex < content.length) {
    final endIndex = startIndex + 20000;
    if (endIndex >= content.length) {
      sections.add(Section('No.${sections.length + 1}',
          content.substring(startIndex).trim(), singleLevel));
      break;
    }

    final nextNewline = content.indexOf('\n', endIndex);
    final chapterEndIndex = nextNewline == -1 ? content.length : nextNewline;

    sections.add(Section('No.${sections.length + 1}',
        content.substring(startIndex, chapterEndIndex).trim(), singleLevel));
    startIndex = chapterEndIndex + 1;
  }

  return sections;
}

Future<File> convertBookText(List<int> bytes, String name, Directory cacheDir,
    {RegExp? chapterPattern}) async {
  final filename = p.posix.basenameWithoutExtension(name.replaceAll('\\', '/'));
  final title =
      RegExp(r'(?<=《)[^》]+').firstMatch(filename)?.group(0) ?? filename;
  final author =
      RegExp(r'(?<=作者：).*').firstMatch(filename)?.group(0) ?? 'Unknown';
  final content = readableBookText(bytes);
  final rule = chapterPattern ??
      RegExp(mixedChapterHeadings, caseSensitive: false, multiLine: true);
  final matches = rule.allMatches(content).toList();
  final sections = matches.isEmpty
      ? _fallbackChunking(filename, content)
      : _buildSectionsFromMatches(
          content: content, matches: matches, fallbackTitle: filename);
  return writeEpub(cacheDir, title, author, sections,
      sourceMd5: md5.convert(bytes).toString());
}

/// Apply the same validation when previewing a migration and converting it.
String readableBookText(List<int> bytes) {
  final content = _normalizeLineBreaks(decodeBookText(bytes));
  if (content.trim().isEmpty ||
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]').hasMatch(content)) {
    throw const FormatException('No readable book text');
  }
  return content;
}
