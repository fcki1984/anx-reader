import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class PdfParsedMetadata {
  const PdfParsedMetadata({
    this.title,
    this.author,
  });

  final String? title;
  final String? author;
}

/// Bounded-memory, ownership-verified PDF metadata reader.
///
/// Only accepts document-level metadata whose ownership can be verified:
/// 1. Plain XMP document packet (`<x:xmpmeta>` / `<rdf:RDF>` -> `<dc:title>`,
///    `<dc:creator>`).
/// 2. Uncompressed PDF `/Info` dictionary **strictly referenced by the latest
///    `trailer` (or `/Type /XRef` cross-reference stream) `/Info N G R` entry**,
///    and only when that trailer has no `/Encrypt` entry.
///
/// Arbitrary `/Title` or `/Author` tokens elsewhere in the file (such as
/// Outline/Bookmark items like `/Title (Chapter one)`) are NEVER read.
/// When verifiable metadata is absent, returns null fields so the caller falls
/// back to the filename and `'Unknown'`.
class PdfMetadataParser {
  const PdfMetadataParser._();

  static const int _maxSliceBytes = 512 * 1024; // 512 KB cap per end
  static const int _maxTargetedObjectReadBytes = 16 * 1024;

  static Future<PdfParsedMetadata> parseFile(String filePath) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        return const PdfParsedMetadata();
      }
      final length = await file.length();
      if (length <= 0) {
        return const PdfParsedMetadata();
      }

      final raf = await file.open();
      try {
        if (length <= _maxSliceBytes * 2) {
          final bytes = await raf.read(length);
          return parseBytes(bytes);
        }

        // Read head + tail slices only to stay O(1) in memory on huge PDFs.
        final headBytes = await raf.read(_maxSliceBytes);
        final tailOffset = length - _maxSliceBytes;
        await raf.setPosition(tailOffset);
        final tailBytes = await raf.read(_maxSliceBytes);

        // 1. Check XMP packets in tail first (incremental updates), then head.
        final tailLatin = latin1.decode(tailBytes, allowInvalid: true);
        final headLatin = latin1.decode(headBytes, allowInvalid: true);

        String? title = _extractXmpFromPacket(tailLatin, 'dc:title') ??
            _extractXmpFromPacket(headLatin, 'dc:title');
        String? author = _extractXmpFromPacket(tailLatin, 'dc:creator') ??
            _extractXmpFromPacket(headLatin, 'dc:creator');

        if (title != null && author != null) {
          return PdfParsedMetadata(
            title: _cleanText(title),
            author: _cleanText(author),
          );
        }

        // 2. Resolve trailer /Info indirect object reference strictly from tail.
        final trailerInfo = _parseLatestTrailerInfoRef(tailLatin);
        if (trailerInfo != null && !trailerInfo.isEncrypted) {
          final ref = trailerInfo.infoRef;
          if (ref != null) {
            Uint8List? infoDictBytes =
                _findIndirectObjectDict(tailBytes, tailLatin, ref.$1, ref.$2) ??
                    _findIndirectObjectDict(
                      headBytes,
                      headLatin,
                      ref.$1,
                      ref.$2,
                    );

            // If /Info object sits in the middle of a large PDF and classic
            // xref table in tail gives its exact byte offset, perform a single
            // tiny targeted read.
            if (infoDictBytes == null) {
              final objOffset =
                  _lookupClassicXrefOffset(tailLatin, ref.$1, ref.$2);
              if (objOffset != null &&
                  objOffset >= 0 &&
                  objOffset < length) {
                final readLen = (length - objOffset)
                    .clamp(0, _maxTargetedObjectReadBytes);
                if (readLen > 0) {
                  await raf.setPosition(objOffset);
                  final chunk = await raf.read(readLen);
                  final chunkLatin = latin1.decode(chunk, allowInvalid: true);
                  infoDictBytes = _findIndirectObjectDict(
                    chunk,
                    chunkLatin,
                    ref.$1,
                    ref.$2,
                  );
                }
              }
            }

            if (infoDictBytes != null) {
              final infoMeta = _parseInfoDictionary(infoDictBytes);
              title ??= infoMeta.title;
              author ??= infoMeta.author;
            }
          }
        }

        return PdfParsedMetadata(
          title: _cleanText(title),
          author: _cleanText(author),
        );
      } finally {
        await raf.close();
      }
    } catch (_) {
      return const PdfParsedMetadata();
    }
  }

  static PdfParsedMetadata parseBytes(Uint8List bytes) {
    if (bytes.isEmpty) return const PdfParsedMetadata();

    // Latin-1 preserves raw byte values 0x00..0xFF 1-to-1 for ASCII scanning.
    final latin = latin1.decode(bytes, allowInvalid: true);

    String? title = _extractXmpFromPacket(latin, 'dc:title');
    String? author = _extractXmpFromPacket(latin, 'dc:creator');

    if (title == null || author == null) {
      final trailerInfo = _parseLatestTrailerInfoRef(latin);
      if (trailerInfo != null &&
          !trailerInfo.isEncrypted &&
          trailerInfo.infoRef != null) {
        final ref = trailerInfo.infoRef!;
        final dictBytes = _findIndirectObjectDict(bytes, latin, ref.$1, ref.$2);
        if (dictBytes != null) {
          final infoMeta = _parseInfoDictionary(dictBytes);
          title ??= infoMeta.title;
          author ??= infoMeta.author;
        }
      }
    }

    return PdfParsedMetadata(
      title: _cleanText(title),
      author: _cleanText(author),
    );
  }

  /// Extracts `<dc:title>` or `<dc:creator>` strictly inside an XMP packet
  /// (`<x:xmpmeta ...>...</x:xmpmeta>` or `<rdf:RDF ...>...</rdf:RDF>`).
  static String? _extractXmpFromPacket(String latin, String tagName) {
    final packetMatches = RegExp(
      r'<(?:x:xmpmeta|rdf:RDF)\b[^>]*>([\s\S]{1,65536}?)</(?:x:xmpmeta|rdf:RDF)>',
      caseSensitive: false,
    ).allMatches(latin).toList();

    for (int i = packetMatches.length - 1; i >= 0; i--) {
      final packet = packetMatches[i].group(1)!;
      final value = _extractXmpTag(packet, tagName);
      if (value != null) return value;
    }
    return null;
  }

  static String? _extractXmpTag(String packet, String tagName) {
    final tagMatch = RegExp(
      '<$tagName\\b[^>]*>([\\s\\S]{1,4096}?)</$tagName>',
      caseSensitive: false,
    ).firstMatch(packet);
    if (tagMatch == null) return null;

    final inner = tagMatch.group(1)!;
    final liMatches = RegExp(
      r'<rdf:li\b[^>]*>([\s\S]*?)</rdf:li>',
      caseSensitive: false,
    ).allMatches(inner);

    final rawValues = <String>[];
    if (liMatches.isNotEmpty) {
      for (final m in liMatches) {
        final decoded = _decodeXmpFragment(m.group(1)!);
        if (decoded.isNotEmpty) rawValues.add(decoded);
      }
    } else {
      final stripped = _decodeXmpFragment(
        inner.replaceAll(RegExp(r'<[^>]+>'), ''),
      );
      if (stripped.isNotEmpty) rawValues.add(stripped);
    }

    if (rawValues.isEmpty) return null;
    return rawValues.join(', ');
  }

  static String _decodeXmpFragment(String raw) {
    String text;
    try {
      text = utf8.decode(latin1.encode(raw), allowMalformed: true);
    } catch (_) {
      text = raw;
    }
    return text
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .trim();
  }

  /// Locates the latest PDF trailer dictionary (either classic `trailer <<...>>`
  /// or cross-reference stream dictionary containing `/Type /XRef`) and extracts
  /// its `/Info N G R` indirect reference and `/Encrypt` presence.
  static _TrailerInfo? _parseLatestTrailerInfoRef(String latin) {
    int bestStart = -1;
    String? bestDict;

    // 1. Classic `trailer << ... >>`
    final trailerRegex = RegExp(r'\btrailer\s*<<');
    for (final m in trailerRegex.allMatches(latin)) {
      final dictStart = m.end - 2;
      final dictEnd = _findMatchingDictEnd(latin, dictStart);
      if (dictEnd != null && dictStart > bestStart) {
        bestStart = dictStart;
        bestDict = latin.substring(dictStart, dictEnd);
      }
    }

    // 2. Cross-reference stream dictionary (`<< ... /Type /XRef ... >>`)
    final xrefTypeRegex = RegExp(r'/Type\s*/XRef\b');
    for (final m in xrefTypeRegex.allMatches(latin)) {
      final dictStart = latin.lastIndexOf('<<', m.start);
      if (dictStart < 0) continue;
      final dictEnd = _findMatchingDictEnd(latin, dictStart);
      if (dictEnd != null && m.end <= dictEnd && dictStart > bestStart) {
        bestStart = dictStart;
        bestDict = latin.substring(dictStart, dictEnd);
      }
    }

    if (bestDict == null) return null;

    final isEncrypted =
        RegExp(r'/Encrypt\s+(\d+\s+\d+\s+R|<<)').hasMatch(bestDict);
    final infoMatch =
        RegExp(r'/Info\s+(\d+)\s+(\d+)\s+R\b').firstMatch(bestDict);
    if (infoMatch == null) {
      return _TrailerInfo(isEncrypted: isEncrypted, infoRef: null);
    }
    final objNum = int.tryParse(infoMatch.group(1)!);
    final genNum = int.tryParse(infoMatch.group(2)!);
    if (objNum == null || genNum == null) {
      return _TrailerInfo(isEncrypted: isEncrypted, infoRef: null);
    }
    return _TrailerInfo(isEncrypted: isEncrypted, infoRef: (objNum, genNum));
  }

  /// Looks up a byte offset for `(objNum, genNum)` in a classic `xref` table
  /// inside [tailLatin] (taking the last matching subsection for incremental updates).
  static int? _lookupClassicXrefOffset(
    String tailLatin,
    int objNum,
    int genNum,
  ) {
    final xrefMatches = RegExp(r'(?:^|[\r\n])xref[\r\n]+').allMatches(tailLatin).toList();
    for (int i = xrefMatches.length - 1; i >= 0; i--) {
      int pos = xrefMatches[i].end;
      while (pos < tailLatin.length) {
        final lineEnd = _nextLineEnd(tailLatin, pos);
        final header = tailLatin.substring(pos, lineEnd).trim();
        pos = _skipLineBreaks(tailLatin, lineEnd);
        if (header.isEmpty) continue;
        if (header.startsWith('trailer')) break;
        final parts = header.split(RegExp(r'\s+'));
        if (parts.length != 2) break;
        final firstObj = int.tryParse(parts[0]);
        final count = int.tryParse(parts[1]);
        if (firstObj == null || count == null || count < 0) break;

        if (objNum >= firstObj && objNum < firstObj + count) {
          final targetIdx = objNum - firstObj;
          int entryPos = pos;
          for (int k = 0; k < targetIdx; k++) {
            final eEnd = _nextLineEnd(tailLatin, entryPos);
            entryPos = _skipLineBreaks(tailLatin, eEnd);
            if (entryPos >= tailLatin.length) return null;
          }
          final targetEnd = _nextLineEnd(tailLatin, entryPos);
          final entryLine = tailLatin.substring(entryPos, targetEnd).trim();
          final entryMatch =
              RegExp(r'^(\d{10})\s+(\d{5})\s+([nf])$').firstMatch(entryLine);
          if (entryMatch != null && entryMatch.group(3) == 'n') {
            final entryGen = int.tryParse(entryMatch.group(2)!);
            if (entryGen == genNum) {
              return int.tryParse(entryMatch.group(1)!);
            }
          }
          return null;
        }

        // Skip subsection entries
        for (int k = 0; k < count && pos < tailLatin.length; k++) {
          final eEnd = _nextLineEnd(tailLatin, pos);
          pos = _skipLineBreaks(tailLatin, eEnd);
        }
      }
    }
    return null;
  }

  static int _nextLineEnd(String s, int start) {
    int i = start;
    while (i < s.length && s.codeUnitAt(i) != 0x0A && s.codeUnitAt(i) != 0x0D) {
      i++;
    }
    return i;
  }

  static int _skipLineBreaks(String s, int pos) {
    int i = pos;
    while (i < s.length && (s.codeUnitAt(i) == 0x0A || s.codeUnitAt(i) == 0x0D)) {
      i++;
    }
    return i;
  }

  /// Finds the exact indirect object `<objNum> <genNum> obj << ... >> endobj`
  /// in [bytes]/[latin] (preferring the last occurrence for incremental updates)
  /// and returns ONLY the slice covering its top-level dictionary `<< ... >>`.
  static Uint8List? _findIndirectObjectDict(
    Uint8List bytes,
    String latin,
    int objNum,
    int genNum,
  ) {
    final objHeader = RegExp(
      '(?:^|[\\r\\n\\s])$objNum\\s+$genNum\\s+obj\\b',
    );
    final matches = objHeader.allMatches(latin).toList();
    for (int i = matches.length - 1; i >= 0; i--) {
      int pos = matches[i].end;
      while (pos < latin.length && _isPdfWhitespace(latin.codeUnitAt(pos))) {
        pos++;
      }
      if (pos + 1 >= latin.length ||
          latin.codeUnitAt(pos) != 0x3C ||
          latin.codeUnitAt(pos + 1) != 0x3C) {
        continue;
      }
      final dictEnd = _findMatchingDictEnd(latin, pos);
      if (dictEnd == null) continue;
      // Ensure this is a direct dictionary object (not a stream object, and
      // followed by `endobj` after optional whitespace).
      int after = dictEnd;
      while (after < latin.length && _isPdfWhitespace(latin.codeUnitAt(after))) {
        after++;
      }
      if (after + 6 <= latin.length &&
          latin.substring(after, after + 6) == 'endobj') {
        return Uint8List.sublistView(bytes, pos, dictEnd);
      }
    }
    return null;
  }

  /// Parses ONLY top-level `/Title` and `/Author` string entries directly inside
  /// a verified `/Info` dictionary slice `<< ... >>`.
  static PdfParsedMetadata _parseInfoDictionary(Uint8List dictBytes) {
    String? title;
    String? author;

    int i = 0;
    if (dictBytes.length < 4 || dictBytes[0] != 0x3C || dictBytes[1] != 0x3C) {
      return const PdfParsedMetadata();
    }
    i = 2;
    int dictDepth = 1;

    while (i < dictBytes.length && dictDepth > 0) {
      final b = dictBytes[i];
      if (_isPdfWhitespace(b)) {
        i++;
        continue;
      }
      // PDF comment `% ... \n`
      if (b == 0x25 /* % */) {
        while (i < dictBytes.length &&
            dictBytes[i] != 0x0A &&
            dictBytes[i] != 0x0D) {
          i++;
        }
        continue;
      }
      // Nested dictionary start `<<`
      if (b == 0x3C && i + 1 < dictBytes.length && dictBytes[i + 1] == 0x3C) {
        dictDepth++;
        i += 2;
        continue;
      }
      // Dictionary end `>>`
      if (b == 0x3E && i + 1 < dictBytes.length && dictBytes[i + 1] == 0x3E) {
        dictDepth--;
        i += 2;
        continue;
      }
      // Skip strings at nested depth
      if (b == 0x28 /* ( */) {
        i = _skipLiteralString(dictBytes, i);
        continue;
      }
      if (b == 0x3C /* < */) {
        i = _skipHexString(dictBytes, i);
        continue;
      }
      // Only inspect name keys at top-level depth == 1.
      if (dictDepth == 1 && b == 0x2F /* / */) {
        final nameStart = i + 1;
        int nameEnd = nameStart;
        while (nameEnd < dictBytes.length &&
            !_isPdfDelimiterOrWhitespace(dictBytes[nameEnd])) {
          nameEnd++;
        }
        final key = latin1.decode(
          Uint8List.sublistView(dictBytes, nameStart, nameEnd),
          allowInvalid: true,
        );
        i = nameEnd;
        while (i < dictBytes.length && _isPdfWhitespace(dictBytes[i])) {
          i++;
        }
        if (key == 'Title' || key == 'Author') {
          String? decoded;
          if (i < dictBytes.length && dictBytes[i] == 0x28 /* ( */) {
            decoded = _readPdfLiteralString(dictBytes, i);
            i = _skipLiteralString(dictBytes, i);
          } else if (i < dictBytes.length &&
              dictBytes[i] == 0x3C &&
              (i + 1 >= dictBytes.length || dictBytes[i + 1] != 0x3C)) {
            decoded = _readPdfHexString(dictBytes, i);
            i = _skipHexString(dictBytes, i);
          }
          if (decoded != null) {
            if (key == 'Title') {
              title = decoded;
            } else {
              author = decoded;
            }
          }
        }
        continue;
      }
      i++;
    }

    return PdfParsedMetadata(
      title: _cleanText(title),
      author: _cleanText(author),
    );
  }

  /// Finds the index immediately after the closing `>>` matching the `<<` at
  /// [dictStart], properly skipping literal strings `(...)`, hex strings `<...>`,
  /// comments, and nested `<< ... >>`.
  static int? _findMatchingDictEnd(String latin, int dictStart) {
    if (dictStart + 1 >= latin.length ||
        latin.codeUnitAt(dictStart) != 0x3C ||
        latin.codeUnitAt(dictStart + 1) != 0x3C) {
      return null;
    }
    int i = dictStart + 2;
    int depth = 1;
    const maxScan = 65536;
    final limit = (dictStart + maxScan).clamp(0, latin.length);

    while (i < limit && depth > 0) {
      final c = latin.codeUnitAt(i);
      if (c == 0x25 /* % */) {
        while (i < limit &&
            latin.codeUnitAt(i) != 0x0A &&
            latin.codeUnitAt(i) != 0x0D) {
          i++;
        }
        continue;
      }
      if (c == 0x28 /* ( */) {
        int parenDepth = 1;
        i++;
        while (i < limit && parenDepth > 0) {
          final sc = latin.codeUnitAt(i);
          if (sc == 0x5C /* \ */) {
            i += 2;
            continue;
          }
          if (sc == 0x28) {
            parenDepth++;
          } else if (sc == 0x29) {
            parenDepth--;
          }
          i++;
        }
        continue;
      }
      if (c == 0x3C && i + 1 < limit && latin.codeUnitAt(i + 1) == 0x3C) {
        depth++;
        i += 2;
        continue;
      }
      if (c == 0x3E && i + 1 < limit && latin.codeUnitAt(i + 1) == 0x3E) {
        depth--;
        i += 2;
        if (depth == 0) return i;
        continue;
      }
      i++;
    }
    return null;
  }

  static int _skipLiteralString(Uint8List bytes, int start) {
    if (start >= bytes.length || bytes[start] != 0x28) return start + 1;
    int i = start + 1;
    int depth = 1;
    while (i < bytes.length && depth > 0) {
      final b = bytes[i];
      if (b == 0x5C) {
        i += 2;
        continue;
      }
      if (b == 0x28) {
        depth++;
      } else if (b == 0x29) {
        depth--;
      }
      i++;
    }
    return i;
  }

  static int _skipHexString(Uint8List bytes, int start) {
    if (start >= bytes.length || bytes[start] != 0x3C) return start + 1;
    int i = start + 1;
    while (i < bytes.length && bytes[i] != 0x3E) {
      i++;
    }
    return i < bytes.length ? i + 1 : i;
  }

  static String? _readPdfLiteralString(Uint8List bytes, int start) {
    if (start >= bytes.length || bytes[start] != 0x28 /* ( */) return null;
    final out = <int>[];
    int depth = 0;
    int i = start;
    const maxLen = 2048;

    while (i < bytes.length && out.length < maxLen) {
      final b = bytes[i];
      if (b == 0x28 /* ( */) {
        if (depth > 0) out.add(b);
        depth++;
        i++;
      } else if (b == 0x29 /* ) */) {
        depth--;
        i++;
        if (depth == 0) break;
        out.add(b);
      } else if (b == 0x5C /* \ */ && i + 1 < bytes.length) {
        i++;
        final next = bytes[i];
        switch (next) {
          case 0x6E: // n
            out.add(0x0A);
            i++;
          case 0x72: // r
            out.add(0x0D);
            i++;
          case 0x74: // t
            out.add(0x09);
            i++;
          case 0x62: // b
            out.add(0x08);
            i++;
          case 0x66: // f
            out.add(0x0C);
            i++;
          case 0x0A: // line continuation LF
            i++;
          case 0x0D: // line continuation CR / CRLF
            i++;
            if (i < bytes.length && bytes[i] == 0x0A) i++;
          default:
            if (next >= 0x30 && next <= 0x37) {
              int oct = next - 0x30;
              i++;
              for (int k = 0; k < 2 && i < bytes.length; k++) {
                final d = bytes[i];
                if (d >= 0x30 && d <= 0x37) {
                  oct = (oct << 3) + (d - 0x30);
                  i++;
                } else {
                  break;
                }
              }
              out.add(oct & 0xFF);
            } else {
              out.add(next);
              i++;
            }
        }
      } else {
        out.add(b);
        i++;
      }
    }

    if (depth != 0 || out.isEmpty) return null;
    return _decodePdfTextBytes(Uint8List.fromList(out));
  }

  static String? _readPdfHexString(Uint8List bytes, int start) {
    if (start >= bytes.length || bytes[start] != 0x3C /* < */) return null;
    if (start + 1 < bytes.length && bytes[start + 1] == 0x3C) return null;

    final hexDigits = <int>[];
    int i = start + 1;
    const maxDigits = 4096;
    while (i < bytes.length && hexDigits.length < maxDigits) {
      final b = bytes[i];
      i++;
      if (b == 0x3E /* > */) {
        break;
      }
      if (_isPdfWhitespace(b)) continue;
      final nibble = _hexNibble(b);
      if (nibble == null) return null;
      hexDigits.add(nibble);
    }

    if (hexDigits.isEmpty) return null;
    if (hexDigits.length.isOdd) hexDigits.add(0);

    final out = Uint8List(hexDigits.length ~/ 2);
    for (int j = 0; j < out.length; j++) {
      out[j] = (hexDigits[j * 2] << 4) | hexDigits[j * 2 + 1];
    }
    return _decodePdfTextBytes(out);
  }

  static String _decodePdfTextBytes(Uint8List raw) {
    if (raw.length >= 2 && raw[0] == 0xFE && raw[1] == 0xFF) {
      final units = <int>[];
      for (int i = 2; i + 1 < raw.length; i += 2) {
        units.add((raw[i] << 8) | raw[i + 1]);
      }
      return String.fromCharCodes(units);
    }
    if (raw.length >= 2 && raw[0] == 0xFF && raw[1] == 0xFE) {
      final units = <int>[];
      for (int i = 2; i + 1 < raw.length; i += 2) {
        units.add((raw[i + 1] << 8) | raw[i]);
      }
      return String.fromCharCodes(units);
    }
    if (raw.length >= 3 &&
        raw[0] == 0xEF &&
        raw[1] == 0xBB &&
        raw[2] == 0xBF) {
      return utf8.decode(raw.sublist(3), allowMalformed: true);
    }
    try {
      return utf8.decode(raw, allowMalformed: false);
    } catch (_) {
      return latin1.decode(raw, allowInvalid: true);
    }
  }

  static bool _isPdfWhitespace(int b) =>
      b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00;

  static bool _isPdfDelimiterOrWhitespace(int b) =>
      _isPdfWhitespace(b) ||
      b == 0x28 || // (
      b == 0x29 || // )
      b == 0x3C || // <
      b == 0x3E || // >
      b == 0x5B || // [
      b == 0x5D || // ]
      b == 0x7B || // {
      b == 0x7D || // }
      b == 0x2F || // /
      b == 0x25; // %

  static int? _hexNibble(int b) {
    if (b >= 0x30 && b <= 0x39) return b - 0x30;
    if (b >= 0x41 && b <= 0x46) return b - 0x41 + 10;
    if (b >= 0x61 && b <= 0x66) return b - 0x61 + 10;
    return null;
  }

  static String? _cleanText(String? value) {
    if (value == null) return null;
    final cleaned = value
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return null;
    return cleaned;
  }
}

class _TrailerInfo {
  const _TrailerInfo({
    required this.isEncrypted,
    required this.infoRef,
  });

  final bool isEncrypted;
  final (int, int)? infoRef;
}
