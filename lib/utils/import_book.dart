import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:path/path.dart' as p;

/// The import dialog deletes its working copies. Keep each basename (also
/// used as the fallback book title) isolated from other files and originals.
final _ownedImports = Expando<Directory>();

Future<void> releaseImportCopies(Iterable<File> files) async {
  for (final file in files) {
    final dir = _ownedImports[file];
    if (dir == null) continue;
    _ownedImports[file] = null;
    try {
      if (await file.exists()) await file.delete();
      await dir.delete();
    } on FileSystemException {
      // Never recursively remove unrelated files from a staging directory.
    }
  }
}

/// Keep the rest of a selection usable if one desktop file disappears
/// before it can be copied. Never treat its external path as a working copy.
Future<({List<File> files, List<String> unavailable})> prepareBookImports(
    Iterable<({String? path, String name})> selected,
    {required bool stage}) async {
  final files = <File>[];
  final unavailable = <String>[];
  for (final item in selected) {
    final path = item.path;
    if (path == null || path.isEmpty) {
      unavailable.add(item.name);
      continue;
    }
    try {
      files.add(stage
          ? await stageBookImport(sourcePath: path, fileName: item.name)
          : File(path));
    } catch (error) {
      AnxLog.warning('Cannot stage selected book (${error.runtimeType})');
      unavailable.add(item.name);
    }
  }
  return (files: files, unavailable: unavailable);
}

Future<File> stageBookImport({
  required String sourcePath,
  required String fileName,
}) async {
  final dir = await (await getAnxTempDir()).createTemp('anx-import-');
  try {
    final name = p.basename(fileName);
    if (name.isEmpty || name == '.' || name == '..')
      throw const FormatException('Invalid file name');
    final staged = await File(sourcePath).copy(p.join(dir.path, name));
    _ownedImports[staged] = dir;
    return staged;
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
  }
}

Future<String> saveImageToLocal(String? imageFile, String name) async {
  if (imageFile == null) {
    return name;
  }
  try {
    // image is base64 encoded
    // data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD//gA8Q1JFQVRPUjogZ2...
    final List<String> parts = imageFile.split(',');
    final String base64String = parts[1];
    final Uint8List pngBytes = base64.decode(base64String);
    final extension = parts[0].split('/')[1].split(';')[0];
    if (!RegExp(r'^[a-zA-Z0-9+.-]+$').hasMatch(extension)) return name;

    name = '$name.$extension';
    final path = getBasePath(name);

    final file = File(path);
    await file.writeAsBytes(pngBytes);

    return name;
  } catch (e) {
    AnxLog.severe('Error saving image\n$e');
    return name;
  }
}

/// Writes [imageBytes] to `<basePath>/<name>.<extension>` and returns the
/// relative DB path (`<name>.<extension>`), or `null` if [imageBytes] is empty
/// or writing to disk fails.
Future<String?> trySaveCoverBytesToLocal(
  Uint8List? imageBytes,
  String name, {
  String extension = 'jpg',
}) async {
  if (imageBytes == null || imageBytes.isEmpty) {
    return null;
  }
  try {
    final fullName = '$name.$extension';
    final filePath = getBasePath(fullName);
    final file = File(filePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(imageBytes, flush: true);
    return fullName;
  } catch (e) {
    AnxLog.severe('Error saving cover bytes\n$e');
    return null;
  }
}

Future<String> saveCoverBytesToLocal(
  Uint8List? imageBytes,
  String name, {
  String extension = 'jpg',
}) async {
  return await trySaveCoverBytesToLocal(
        imageBytes,
        name,
        extension: extension,
      ) ??
      name;
}
