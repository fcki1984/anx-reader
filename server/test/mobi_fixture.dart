import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Two-record synthetic Palm database with one uncompressed UTF-8 HTML record.
Uint8List mobiFixture(
    {bool protected = false,
    bool kf8 = false,
    String chapter = '第一章',
    String content = '山巅晨雾雁群归来。'}) {
  final text = utf8.encode(
      '<html><head><title>测试</title></head><body><h1>$chapter</h1><p>$content</p></body></html>');
  const first = 96;
  final titleOffset = kf8 ? 280 : 248;
  final second = first + titleOffset + 4;
  final bytes = Uint8List(second + text.length)
    ..setAll(0, ascii.encode('Test'))
    ..setAll(60, ascii.encode('BOOKMOBI'))
    ..setAll(first + 16, ascii.encode('MOBI'))
    ..setAll(first + titleOffset, ascii.encode('Test'))
    ..setAll(second, text);
  final data = ByteData.sublistView(bytes)
    ..setUint16(76, 2)
    ..setUint32(78, first)
    ..setUint32(86, second)
    ..setUint32(90, 1)
    ..setUint16(first, 1)
    ..setUint32(first + 4, text.length)
    ..setUint16(first + 8, 1)
    ..setUint16(first + 10, 4096)
    ..setUint16(first + 12, protected ? 2 : 0)
    ..setUint32(first + 20, titleOffset - 16)
    ..setUint32(first + 24, 2)
    ..setUint32(first + 28, 65001)
    ..setUint32(first + 32, 123)
    ..setUint32(first + 36, kf8 ? 8 : 6)
    ..setUint32(first + 84, titleOffset)
    ..setUint32(first + 88, 4);
  for (final pos in [
    40,
    44,
    48,
    52,
    56,
    60,
    64,
    68,
    72,
    76,
    108,
    112,
    244,
    if (kf8) ...[192, 248, 252, 260]
  ]) {
    data.setUint32(first + pos, 0xffffffff);
  }
  return bytes;
}

bool hasMobiTool() {
  try {
    return Process.runSync('prlimit', ['--', 'mobitool', '-v']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}
