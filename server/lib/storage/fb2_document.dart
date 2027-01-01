import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

/// Missing local tools and resource failures are not malformed books.
class Fb2Unavailable implements Exception {
  const Fb2Unavailable();
}

class Fb2Document {
  static Future<void> validate(File file, bool zipped) =>
      _read(file, zipped: zipped, check: true).drain<void>();

  static Stream<({int index, int total, String title, String text})> sections(
      File file) async* {
    int? total;
    var title = '';
    await for (final line in _read(file)) {
      if (total == null) {
        total = int.parse(line);
        continue;
      }
      final row = jsonDecode(line) as List;
      title = row[1] as String? ?? title;
      yield (
        index: row[0] as int,
        total: total,
        title: title,
        text: row[2] as String
      );
    }
    if (total == null) throw const Fb2Unavailable();
  }

  // Inspect the central directory lazily. Match Foliate's first mixed-case
  // .fb2 and its legacy fallback, without inflating unrelated archive members.
  static List<int> _bounds(File file, bool? zipped) {
    final input = InputFileStream(file.path);
    try {
      final length = input.length;
      final isZip = length >= 4 && input.readUint32() == 0x04034b50;
      if (zipped != null && isZip != zipped) throw const FormatException();
      if (!isZip) return [0, length, length, 0, -1];
      input.position = 0;
      final directory = ZipDirectory();
      ZipFileHeader? selected;
      for (final header
          in directory.headers(input, verify: true, files: false)) {
        selected ??= header;
        if (header.filename.toLowerCase().endsWith('.fb2')) {
          selected = header;
          break;
        }
      }
      const invalid = FormatException('Invalid FB2 archive');
      if (selected == null ||
          selected.compressedSize <= 0 ||
          selected.uncompressedSize <= 0 ||
          selected.generalPurposeBitFlag & 1 != 0 ||
          !const {0, 8}.contains(selected.compressionMethod)) throw invalid;
      input.position = selected.localHeaderOffset;
      final local = ZipFile(selected)..read(input, verify: true);
      if (local.flags & 1 != 0 ||
          local.unsupportedMethod != null ||
          local.compressionMethod !=
              (selected.compressionMethod == 0
                  ? CompressionType.none
                  : CompressionType.deflate)) throw invalid;
      input.position = selected.localHeaderOffset + 26;
      final name = input.readUint16(), extra = input.readUint16();
      final offset = input.position + name + extra;
      if (offset > directory.centralDirectoryOffset - selected.compressedSize)
        throw invalid;
      return [
        offset,
        selected.compressedSize,
        selected.uncompressedSize,
        selected.compressionMethod,
        selected.crc32
      ];
    } finally {
      input.closeSync();
    }
  }

  static Stream<String> _read(File file,
      {bool? zipped, bool check = false}) async* {
    final bounds = _bounds(file, zipped);
    final env = Platform.environment;
    const name = 'fb2_stream.py';
    final path = [
      if (env['ANX_LOCAL_WORKER'] case final worker?)
        p.join(p.dirname(worker), name),
      p.join(p.dirname(Platform.resolvedExecutable), name),
      p.join('tool', name),
      p.join('server', 'tool', name),
    ].where((path) => File(path).existsSync()).firstOrNull;
    if (path == null) throw const Fb2Unavailable();
    final Process process;
    try {
      process = await Process.start(
          'python3',
          [
            '-I',
            '-B',
            '-X',
            'utf8',
            path,
            check ? 'check' : 'extract',
            file.absolute.path,
            ...bounds.map((v) => '$v'),
          ],
          includeParentEnvironment: false,
          environment: {
            for (final name in ['PATH', 'SystemRoot', 'SYSTEMROOT'])
              if (env[name] != null) name: env[name]!,
          });
    } on ProcessException {
      throw const Fb2Unavailable();
    }
    final errors = process.stderr.drain<void>();
    try {
      await process.stdin.close();
      yield* process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      switch (await process.exitCode) {
        case 0:
          return;
        case 3:
          throw const FormatException('Invalid FB2');
        case 4:
          throw const FileSystemException('Cannot read FB2');
        default:
          throw const Fb2Unavailable();
      }
    } finally {
      process.kill();
      await process.exitCode;
      await errors;
    }
  }
}
