part of 'text.dart';

// Decode twice from the verified temporary source. The first pass establishes
// the encoding and whether there are chapter headings anywhere in the file.
// The second emits bounded spine files, even for one unterminated line.
typedef _ReadText = Stream<String> Function();

Stream<String> _wideText(
    File file, int width, bool littleEndian, bool bom) async* {
  final input = await file.open();
  try {
    if (bom) await input.setPosition(width);
    while (true) {
      final bytes = await input.read(64 << 10);
      if (bytes.isEmpty) return;
      if (bytes.length % width != 0)
        throw const FormatException('Incomplete character');
      if (width == 4) {
        yield littleEndian
            ? const Utf32Decoder().decodeUtf32Le(bytes, 0, bytes.length, false)
            : const Utf32Decoder().decodeUtf32Be(bytes, 0, bytes.length, false);
        continue;
      }
      var end = bytes.length;
      final high = bytes[end - (littleEndian ? 1 : 2)];
      if (end > 2 && high >= 0xd8 && high <= 0xdb) {
        end -= 2;
        await input.setPosition(await input.position() - 2);
      }
      yield littleEndian
          ? const Utf16Decoder().decodeUtf16Le(bytes, 0, end, false)
          : const Utf16Decoder().decodeUtf16Be(bytes, 0, end, false);
    }
  } finally {
    await input.close();
  }
}

const _resourceChars = 256 << 10;
final _heading = RegExp(mixedChapterHeadings, caseSensitive: false);
final _badCharacters = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]');

// Use a bounded carry instead of LineSplitter's unbounded pending line.
// Keep a split line out of heading detection, including its last piece.
Stream<({String text, bool split, bool terminated})> _lines(
    _ReadText read) async* {
  final pending = StringBuffer();
  var cr = false, split = false;
  final separator = RegExp(r'[\r\n]');
  await for (final text in read()) {
    if (text.isEmpty) continue;
    var start = cr && text.startsWith('\n') ? 1 : 0;
    cr = false;
    for (final match in separator.allMatches(text, start)) {
      if (!(cr && match.start == start && text[match.start] == '\n')) {
        pending.write(text.substring(start, match.start));
        yield (text: pending.toString(), split: split, terminated: true);
        pending.clear();
        split = false;
      }
      cr = text[match.start] == '\r';
      start = match.end;
    }
    if (start < text.length) {
      cr = false;
      pending.write(text.substring(start));
      if (pending.length >= _resourceChars) {
        yield (text: pending.toString(), split: true, terminated: false);
        pending.clear();
        split = true;
      }
    }
  }
  if (pending.isNotEmpty)
    yield (text: pending.toString(), split: split, terminated: false);
}

Future<({_ReadText read, bool headings, bool long})> _inspectText(
    File file) async {
  final head = await file.openRead(0, 4).expand((c) => c).toList();
  final width = hasUtf32Bom(head)
      ? 4
      : hasUtf16Bom(head)
          ? 2
          : 0;
  final sources = <_ReadText>[
    if (width != 0)
      () => _wideText(file, width, head[0] == 0xff, true)
    else ...[
      () => file.openRead().transform(utf8.decoder),
      () => file.openRead().transform(gbk.decoder),
      () => file.openRead().transform(latin1.decoder),
      () => _wideText(file, 2, false, false),
      () => _wideText(file, 4, false, false),
    ],
  ];
  for (final (i, read) in sources.indexed) {
    var sample = '';
    var length = 0;
    var headings = false, readable = false;
    try {
      await for (final line in _lines(read)) {
        final text = line.text;
        if (_badCharacters.hasMatch(text))
          throw const FormatException('No readable book text');
        if (sample.length < 500 && i > 0) {
          sample +=
              text.substring(0, (500 - sample.length).clamp(0, text.length)) +
                  '\n';
        }
        length += text.length + (line.terminated ? 1 : 0);
        readable |= text.trim().isNotEmpty;
        if (!headings && !line.split) headings = _heading.hasMatch(text);
      }
      if (!readable) throw const FormatException('No readable book text');
      if (i > 0 && _checkGarbled(sample)) continue;
      return (read: read, headings: headings, long: length > 20000);
    } on FormatException catch (e) {
      // Invalid controls in decoded text must not be reinterpreted as a
      // different encoding, e.g. a binary file consisting entirely of NULs.
      if (e.message == 'No readable book text' || width != 0) rethrow;
    }
  }
  throw const FormatException('No readable book text');
}

Future<void> validateBookTextFile(File file) async {
  await _inspectText(file);
}

Future<File> convertBookTextFile(
    File file, String name, Directory cacheDir, String sourceMd5) async {
  final filename = p.posix.basenameWithoutExtension(name.replaceAll('\\', '/'));
  final title =
      RegExp(r'(?<=《)[^》]+').firstMatch(filename)?.group(0) ?? filename;
  final author =
      RegExp(r'(?<=作者：).*').firstMatch(filename)?.group(0) ?? 'Unknown';
  final info = await _inspectText(file);
  Stream<Section> sections() async* {
    final body = StringBuffer();
    var number = 1;
    var heading = info.headings
        ? ''
        : info.long
            ? 'No.1'
            : filename;
    var continuation = false;
    Section take() {
      final section = Section(heading, body.toString().trim(), 1,
          continuation: continuation);
      body.clear();
      return section;
    }

    await for (final line in _lines(info.read)) {
      if (info.headings && !line.split && _heading.hasMatch(line.text)) {
        if (heading.isNotEmpty || body.toString().trim().isNotEmpty)
          yield take();
        body.clear();
        heading = line.text.trim();
        continuation = false;
      } else {
        if (body.length >= _resourceChars) {
          yield take();
          heading = '';
          continuation = true;
        }
        body.writeln(line.text);
        if (!info.headings &&
            info.long &&
            line.terminated &&
            body.length > 20000) {
          yield take();
          heading = 'No.${++number}';
          continuation = false;
        }
      }
    }
    if (body.isNotEmpty || info.headings && heading.isNotEmpty) yield take();
  }

  return writeEpubSections(cacheDir, title, author, sections(),
      sourceMd5: sourceMd5);
}
