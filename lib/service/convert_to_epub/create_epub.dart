import 'dart:io';
import 'package:anx_sync_core/epub.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';

Future<File> createEpub(
  String titleString,
  String authorString,
  List<Section> sections, {
  String? sourceMd5,
}) async =>
    writeEpub(await getAnxTempDir(), titleString, authorString, sections,
        sourceMd5: sourceMd5);
