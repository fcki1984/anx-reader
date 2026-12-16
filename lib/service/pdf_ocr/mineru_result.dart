import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:archive/archive.dart';
import 'package:html/parser.dart' as html;

import 'ocr_types.dart';

const _maxJson = 4 * 1024 * 1024;

bool isMineruZip(Uint8List bytes) =>
    bytes.length >= 4 && bytes[0] == 0x50 && bytes[1] == 0x4b;

/// Official V4 archives include layout.json, model output, images, and more.
/// Inspect only the directory and decompress one bounded, CRC-checked result
/// in memory. In particular, never extract arbitrary paths or links to disk.
Uint8List _resultFile(Uint8List bytes) {
  ZipFileHeader? selected;
  int priority = 100;
  int count = 0;
  final entries =
      ZipDirectory().headers(InputMemoryStream(bytes), verify: true);
  for (final entry in entries) {
    if (++count > 1024) throw const FormatException();
    final name = entry.filename.split('/').last.toLowerCase();
    final rank = switch (name) {
      'layout.json' => 0,
      'structured_content.json' => 1,
      'middle_json.json' || 'middle.json' => 2,
      _ when name.endsWith('_middle.json') => 3,
      _ when name.endsWith('content_list.json') => 4,
      _ => 100,
    };
    if (rank < priority) {
      selected = entry;
      priority = rank;
    }
  }
  if (selected == null ||
      selected.uncompressedSize < 1 ||
      selected.uncompressedSize > _maxJson ||
      (selected.externalFileAttributes >> 16) & 0xf000 == 0xa000) {
    throw const FormatException();
  }
  final file = selected.file!;
  if (file.flags & 1 != 0 ||
      file.uncompressedSize != selected.uncompressedSize ||
      !{CompressionType.none, CompressionType.deflate}
          .contains(file.compressionMethod)) {
    throw const FormatException();
  }
  file.verify = file.throwOnError = true;
  return file.getStream().toUint8List();
}

/// Decode a single rendered page. V4 pipeline has absolute line boxes;
/// DocVortex uses normalized block boxes and legacy content lists use 0–1000.
List<OcrLine> decodeMineruResult(Uint8List bytes) {
  if (isMineruZip(bytes)) bytes = _resultFile(bytes);
  if (bytes.length > _maxJson) throw const FormatException();
  dynamic data = jsonDecode(utf8.decode(bytes));
  if (data case {'results': Map results}) {
    final result = results.values.single;
    data = result['middle_json'] ?? result['content_list'];
    if (data is String) data = jsonDecode(data);
  }

  final lines = <OcrLine>[];
  switch (data) {
    case {'pdf_info': [Map page]}:
      final size = page['page_size'];
      if (size is! List || size.length != 2) throw const FormatException();
      final width = (size[0] as num).toDouble();
      final height = (size[1] as num).toDouble();
      if (!width.isFinite || !height.isFinite || width <= 0 || height <= 0) {
        throw const FormatException();
      }
      final blocks = page['para_blocks'];
      _readBlocks(
          lines,
          blocks is List && blocks.isNotEmpty
              ? blocks
              : page['preproc_blocks'] ?? blocks,
          width,
          height);
      final discarded = page['discarded_blocks'];
      if (discarded is List) _readBlocks(lines, discarded, width, height);
    case {'pages': [{'blocks': List blocks}]}:
      _readBlocks(lines, blocks, 1, 1);
    case List blocks:
      if (blocks.any((b) => b['page_idx'] != null && b['page_idx'] != 0)) {
        throw const FormatException();
      }
      _readBlocks(lines, blocks, 1000, 1000);
    default:
      throw const FormatException();
  }
  return lines;
}

void _readBlocks(List<OcrLine> output, List blocks, double width, double height,
    [int depth = 0]) {
  if (depth > 12) throw const FormatException();
  for (final block in blocks.cast<Map>()) {
    final children = block['lines'] ?? block['blocks'];
    if (children is List && children.isNotEmpty) {
      _readBlocks(output, children, width, height, depth + 1);
      continue;
    }
    final spans = block['spans'] ?? block['content'];
    final text = (spans is List
            ? spans.whereType<Map>().map(_text).join()
            : _text(block))
        .trim();
    if (text.isNotEmpty) {
      if (output.length >= 10000) throw const FormatException();
      output.add(OcrLine(text: text, box: _box(block['bbox'], width, height)));
    }
    for (final key in ['captions', 'footnotes']) {
      if (block[key] case List notes) {
        _readBlocks(output, notes, width, height, depth + 1);
      }
    }
  }
}

String _text(Map item) {
  final raw =
      item['content'] ?? item['text'] ?? item['html'] ?? item['table_body'];
  if (raw is! String) return '';
  if (item['type'] != 'table' || !raw.contains('<')) return raw;
  // Older backends return OCR table cells only as HTML. Parse locally as
  // inert markup so the user can edit tab-separated text instead of tags.
  final table = html.parseFragment(raw);
  final rows = table.querySelectorAll('tr');
  if (rows.isEmpty) return table.text ?? '';
  return rows
      .map((row) => row.children.map((cell) => cell.text.trim()).join('\t'))
      .join('\n');
}

Rect _box(Object? raw, double width, double height) {
  if (raw case [num left, num top, num right, num bottom]) {
    final rect = Rect.fromLTRB(
            left / width, top / height, right / width, bottom / height)
        .intersect(const Rect.fromLTWH(0, 0, 1, 1));
    if (rect.isFinite && !rect.isEmpty) return rect;
  }
  // Some structured blocks have text but no coordinates. Keep them editable
  // without inventing a highlight on the original page.
  return Rect.zero;
}
