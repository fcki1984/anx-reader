import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// Extract the old client archive only into a new private staging directory.
Future<T> withBackupDirectory<T>(
    File input, Future<T> Function(Directory) use) async {
  final scratch = Directory.systemTemp.createTempSync('anx-migrate-');
  try {
    final stream = InputFileStream(input.path);
    try {
      final archive = ZipDecoder().decodeStream(stream, verify: true);
      try {
        final seen = <String>{};
        for (final item in archive) {
          final name = item.name.replaceAll('\\', '/');
          final path = p.joinAll([scratch.path, ...p.posix.split(name)]);
          if (item.isSymbolicLink ||
              name.isEmpty ||
              name.startsWith('/') ||
              name.contains(':') ||
              name.split('/').contains('..') ||
              !p.isWithin(scratch.path, path) ||
              !seen.add(p.normalize(path))) {
            throw const FormatException('Unsafe or duplicate ZIP entry');
          }
          if (!item.isFile) continue;
          final file = File(path);
          file.parent.createSync(recursive: true);
          final output = OutputFileStream(path);
          try {
            item.writeContent(output);
          } finally {
            output.closeSync();
          }
          if (file.lengthSync() != item.size)
            throw const FormatException('Incomplete ZIP entry');
        }
      } finally {
        archive.clearSync();
      }
    } finally {
      stream.closeSync();
    }
    if (!File(p.join(scratch.path, 'databases', 'app_database.db'))
            .existsSync() &&
        !File(p.join(scratch.path, 'app_database.db')).existsSync())
      throw const FormatException('Missing backup database');
    return await use(scratch);
  } finally {
    await scratch.delete(recursive: true);
  }
}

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
