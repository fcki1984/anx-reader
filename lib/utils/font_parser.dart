import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

Map<String, int> fontCache = {
  'en': 1033,
  'zh': 2052,
};

typedef _FontCacheKey = (String path, int size, int modifiedMs, String lang);

final Map<_FontCacheKey, String> _fontNameCache = {};
const int _maxFontNameCacheEntries = 256;

@visibleForTesting
int fontNameParseCount = 0;

@visibleForTesting
void clearFontNameCache() {
  _fontNameCache.clear();
  fontNameParseCount = 0;
}

String getFontNameFromFile(File file) {
  final languageCode = Prefs().locale?.languageCode ??
      Platform.localeName.split(RegExp(r'[_-]')).first;

  FileStat stat;
  try {
    stat = file.statSync();
  } on FileSystemException {
    return 'Invalid font file';
  }
  if (stat.type != FileSystemEntityType.file || stat.size < 12) {
    return 'Invalid font file';
  }

  final key = (
    file.path,
    stat.size,
    stat.modified.millisecondsSinceEpoch,
    languageCode,
  );
  final cached = _fontNameCache[key];
  if (cached != null) {
    return cached;
  }

  fontNameParseCount++;
  final parsed = _parseFontName(file, stat.size, languageCode);
  if (_fontNameCache.length >= _maxFontNameCacheEntries) {
    _fontNameCache.remove(_fontNameCache.keys.first);
  }
  _fontNameCache[key] = parsed;
  return parsed;
}

String _parseFontName(File file, int fileSize, String languageCode) {
  RandomAccessFile? raf;
  try {
    raf = file.openSync();
    final header = raf.readSync(12);
    if (header.length < 12) return 'Invalid font file';

    final numTables = _readUint16(header, 4);
    if (numTables <= 0 || numTables > 256) return 'Invalid font file';

    final dirBytes = numTables * 16;
    if (12 + dirBytes > fileSize) return 'Invalid font file';
    final directory = raf.readSync(dirBytes);
    if (directory.length < dirBytes) return 'Invalid font file';

    int? nameOffset;
    int? nameLength;
    for (int i = 0; i < numTables; i++) {
      final offset = i * 16;
      if (directory[offset] == 0x6E && // 'n'
          directory[offset + 1] == 0x61 && // 'a'
          directory[offset + 2] == 0x6D && // 'm'
          directory[offset + 3] == 0x65) {
        // 'e'
        nameOffset = _readUint32(directory, offset + 8);
        nameLength = _readUint32(directory, offset + 12);
        break;
      }
    }

    if (nameOffset == null ||
        nameLength == null ||
        nameLength < 6 ||
        nameOffset + nameLength > fileSize) {
      return 'Invalid font file';
    }

    raf.setPositionSync(nameOffset);
    final nameTable = raf.readSync(nameLength);
    if (nameTable.length < 6) return 'Invalid font file';

    final count = _readUint16(nameTable, 2);
    final stringOffset = _readUint16(nameTable, 4);
    final specifiedLanguageId = fontCache[languageCode] ?? fontCache['en']!;

    for (int i = 0; i < count; i++) {
      final recordOffset = 6 + i * 12;
      if (recordOffset + 12 > nameTable.length) break;

      final platformID = _readUint16(nameTable, recordOffset);
      final languageID = _readUint16(nameTable, recordOffset + 4);
      final nameID = _readUint16(nameTable, recordOffset + 6);

      if (nameID == 1 && platformID == 3 && languageID == specifiedLanguageId) {
        final length = _readUint16(nameTable, recordOffset + 8);
        final offset = _readUint16(nameTable, recordOffset + 10);
        final start = stringOffset + offset;
        if (length > 0 && start + length <= nameTable.length) {
          return _readUnicodeString(nameTable, start, length);
        }
      }
    }

    return file.path.split(Platform.pathSeparator).last.split('.').first;
  } on FileSystemException {
    return 'Invalid font file';
  } finally {
    raf?.closeSync();
  }
}

String _readUnicodeString(Uint8List data, int offset, int length) {
  List<int> codeUnits = [];
  for (int i = 0; i + 1 < length; i += 2) {
    codeUnits.add((data[offset + i] << 8) | data[offset + i + 1]);
  }
  return String.fromCharCodes(codeUnits);
}

int _readUint16(Uint8List data, int offset) {
  return (data[offset] << 8) | data[offset + 1];
}

int _readUint32(Uint8List data, int offset) {
  return (data[offset] << 24) |
      (data[offset + 1] << 16) |
      (data[offset + 2] << 8) |
      data[offset + 3];
}
