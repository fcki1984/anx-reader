import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';

bool matchesTextSource(File file, String expected) {
  if (!file.path.toLowerCase().endsWith('.epub')) return false;
  final input = InputFileStream(file.path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    try {
      final marker = archive.findFile('META-INF/anx-txt.md5');
      return marker != null &&
          marker.size == 32 &&
          archive.findFile('OEBPS/content.opf') != null &&
          archive.findFile('OEBPS/xhtml/0.xhtml') != null &&
          ascii.decode(marker.content) == expected;
    } finally {
      archive.clearSync();
    }
  } on Object {
    return false;
  } finally {
    input.closeSync();
  }
}
