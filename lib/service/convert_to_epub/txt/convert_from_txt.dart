import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_sync_core/epub.dart';

String readFileWithEncoding(File file) =>
    decodeBookText(file.readAsBytesSync());

Future<File> convertFromTxt(File file) async {
  final rule = Prefs().activeChapterSplitRule;
  RegExp? pattern;
  try {
    pattern = rule.buildRegExp();
  } on FormatException catch (error) {
    AnxLog.warning(
        'Convert: Invalid chapter split rule ${rule.name}, using default. $error');
  }
  return convertBookText(
      await file.readAsBytes(), file.path, await getAnxTempDir(),
      chapterPattern: pattern);
}
