import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_sync_core/epub.dart';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late File input;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anx-txt-');
    input = File('${dir.path}/test.txt');
  });
  tearDown(() => dir.delete(recursive: true));

  Future<Map<String, String>> convert(List<int> bytes) async {
    await input.writeAsBytes(bytes);
    await validateBookTextFile(input);
    final file = await convertBookTextFile(
        input, 'test.txt', dir, md5.convert(bytes).toString());
    final archive = ZipDecoder().decodeBytes(await file.readAsBytes());
    return {
      for (final entry in archive)
        if (entry.isFile) entry.name: utf8.decode(entry.content)
    };
  }

  test('detects a late heading and GBK character crossing a 64 KiB read',
      () async {
    final text = '${'a' * 65535}读完\r\n第一章\r\n正文';
    final files = await convert(gbk.encode(text));
    expect(files['OEBPS/xhtml/0.xhtml'], contains('读完</p>'));
    expect(files['OEBPS/xhtml/1.xhtml'], contains('<h1>第一章</h1>'));
    expect(files['OEBPS/xhtml/1.xhtml'], contains('<p>正文</p>'));
  });

  for (final order in [Endian.little, Endian.big]) {
    for (final width in [2, 4]) {
      test(
          'BOM ${width * 8} ${order == Endian.little ? 'LE' : 'BE'} preserves supplementary characters at a read boundary',
          () async {
        final text = '﻿${'a' * 32767}🏮正文末端';
        final code = width == 2 ? text.codeUnits : text.runes.toList();
        final bytes = ByteData(code.length * width);
        for (var i = 0; i < code.length; i++) {
          if (width == 2) {
            bytes.setUint16(2 * i, code[i], order);
          } else {
            bytes.setUint32(4 * i, code[i], order);
          }
        }
        final files = await convert(bytes.buffer.asUint8List());
        expect(files['OEBPS/xhtml/0.xhtml'], contains('🏮正文末端</p>'));
      });
    }
  }

  test('one giant line keeps its one fallback heading and terminal marker',
      () async {
    final files = await convert(utf8.encode('${'x' * 600000}尾标'));
    final pages = files.entries
        .where((e) => e.key.endsWith('.xhtml'))
        .map((e) => e.value)
        .toList();
    expect(pages, hasLength(3));
    expect(
        'x'.allMatches(pages.join().replaceAll(RegExp('<[^>]+>'), '')).length,
        600000);
    expect(pages.join(), contains('尾标'));
    expect('No.'.allMatches(files['OEBPS/toc.ncx']!).length, 1);
  });

  test('tiny inputs, CRLF at a boundary and incomplete characters', () async {
    expect((await convert([65]))['OEBPS/xhtml/0.xhtml'], contains('<p>A</p>'));
    final files = await convert(utf8.encode('${'b' * 65535}\r\n第一章\r终点'));
    expect(files['OEBPS/xhtml/1.xhtml'], contains('<p>终点</p>'));
    for (final invalid in [
      [0, 0],
      [32, 10],
      [0xff, 0xfe, 65],
      [0, 0, 0xfe, 0xff, 0, 65]
    ]) {
      await input.writeAsBytes(invalid);
      await expectLater(validateBookTextFile(input), throwsFormatException);
    }
  });
}
