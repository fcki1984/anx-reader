import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:image/image.dart' as img;
import 'package:anx_sync_core/pdf_ocr_geometry.dart';
import 'dart:typed_data';

/// Local tools only. No shell, original file upload or vendor credentials.
/// Stream text, bound buffered output and wall time, and reap each child.
abstract final class PdfTools {
  static int _active = 0;

  static Future<T> _pipe<T>(String command, List<String> args,
      Future<T> Function(Stream<List<int>>) consume) async {
    if (_active >= 4) throw const PdfBusy();
    _active++;
    try {
      final process = await Process.start(command, args);
      final timer = Timer(const Duration(seconds: 45),
          () => process.kill(ProcessSignal.sigkill));
      final errors = process.stderr.drain<void>();
      try {
        final read = consume(process.stdout);
        await Future.wait<void>([
          read.then<void>((_) {}),
          process.stdin.close().then<void>((_) {}),
          errors,
        ], eagerError: true);
        if (await process.exitCode != 0)
          throw const FormatException('PDF tool failed');
        return await read;
      } finally {
        timer.cancel();
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
    } finally {
      _active--;
    }
  }

  static Future<Uint8List> _run(String command, List<String> args) =>
      _pipe(command, args, (stream) async {
        final output = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          if (output.length + chunk.length > 12 << 20) {
            throw const FormatException('PDF tool output limit exceeded');
          }
          output.add(chunk);
        }
        return output.takeBytes();
      });

  static const _decode = Utf8Decoder(allowMalformed: true);

  /// Selecting one physical page still emits the entire bookmark tree.
  /// Only the outline should be retained, regardless of the first page size.
  static Future<T> outline<T>(String path,
      Future<T> Function(int pages, Stream<String> xml) read) async {
    final file = File(path).absolute.path;
    final pages = await checkPage(file, 1);
    return _pipe(
        'pdftohtml',
        [
          '-q',
          '-xml',
          '-i',
          '-stdout',
          '-enc',
          'UTF-8',
          '-f',
          '1',
          '-l',
          '1',
          file
        ],
        (stream) => read(pages, stream.transform(_decode)));
  }

  static Future<List<String>> text(String path, {int? onlyPage}) async {
    if (onlyPage != null && onlyPage < 1)
      throw const FormatException('Invalid PDF page');
    return _text(path, onlyPage, onlyPage);
  }

  static Future<List<String>> _text(String path, int? first, int? last) async {
    // Poppler emits an FF for every physical page, including empty scans.
    // At its default scale Poppler silently drops the tail of pages with
    // many tiny glyphs. This changes text coordinates only, never rasterizes.
    final args = [
      '-r',
      '600',
      '-enc',
      'UTF-8',
      '-eol',
      'unix',
      if (first != null) ...['-f', '$first', '-l', '$last'],
      File(path).absolute.path,
      '-'
    ];
    // Batches can split again. A single physical page cannot, so decode
    // directly into its result instead of retaining another byte buffer.
    final text = first != null && first == last
        ? await _pipe(
            'pdftotext', args, (stream) => stream.transform(_decode).join())
        : _decode.convert(await _run('pdftotext', args));
    final pages = text.split('\f');
    if (pages.isNotEmpty && pages.last.isEmpty) pages.removeLast();
    return pages;
  }

  /// Keep the normal single process for small documents. When its bounded
  /// pipe fills, bisect the physical page range until each result fits.
  static Stream<({int first, int total, List<String> pages})> textBatches(
      String path,
      {({int first, int last, int total})? range}) async* {
    final file = File(path).absolute.path;
    final int total;
    if (range == null) {
      try {
        final pages = await text(path);
        yield (first: 1, total: pages.length, pages: pages);
        return;
      } on FormatException catch (error) {
        if (error.message != 'PDF tool output limit exceeded') rethrow;
      }
      total = await checkPage(file, 1);
    } else {
      total = range.total;
      if (range.first < 1 || range.first > range.last || range.last > total) {
        throw const FormatException('Invalid PDF page range');
      }
    }
    Stream<({int first, int total, List<String> pages})> read(
        int first, int last) async* {
      try {
        final pages = await _text(file, first, last);
        if (pages.length != last - first + 1) {
          throw const FormatException('Inconsistent PDF page count');
        }
        yield (first: first, total: total, pages: pages);
      } on FormatException catch (error) {
        if (error.message != 'PDF tool output limit exceeded' || first == last)
          rethrow;
        final middle = (first + last) ~/ 2;
        yield* read(first, middle);
        yield* read(middle + 1, last);
      }
    }

    if (range != null) {
      yield* read(range.first, range.last);
      return;
    }
    if (total == 1) {
      yield* read(1, 1);
      return;
    }
    final middle = total ~/ 2;
    yield* read(1, middle);
    yield* read(middle + 1, total);
  }

  static Future<Uint8List> _render(String path, int page, int size,
          {bool jpeg = false}) =>
      _run('pdftoppm', [
        '-f',
        '$page',
        '-l',
        '$page',
        '-singlefile',
        '-cropbox',
        '-hide-annotations',
        '-scale-to',
        '$size',
        if (jpeg) '-jpeg',
        File(path).absolute.path,
      ]);

  static Future<Uint8List> thumbnail(String path, int page) =>
      _render(path, page, 768, jpeg: true);

  /// Stored OCR or corrected text alone is not proof of a physical page.
  static Future<int> checkPage(String path, int page,
      {bool forImage = false}) async {
    // Discard unrelated metadata such as an unusually long title. Keep all
    // matching lines so ambiguous counts/permissions still fail closed.
    final info = await _pipe(
        'pdfinfo',
        [File(path).absolute.path],
        (stream) => stream
            .transform(_decode)
            .transform(const LineSplitter())
            .where((line) =>
                line.startsWith('Pages:') || line.startsWith('Encrypted:'))
            .join('\n'));
    final counts = RegExp(r'^Pages:[ \t]+(\d+)[ \t]*$', multiLine: true)
        .allMatches(info)
        .toList();
    final restrictions = RegExp(r'^Encrypted:[ \t]+(.+)$', multiLine: true)
        .allMatches(info)
        .toList();
    final pages = counts.length == 1 ? int.tryParse(counts.single[1]!) : null;
    if (page < 1 || pages == null || page > pages) {
      throw const FormatException('Invalid PDF page or metadata');
    }
    if (!forImage) return pages;
    if (restrictions.length != 1)
      throw const FormatException('Unknown PDF permissions');
    final rights = restrictions.single[1]!.trim();
    if (rights != 'no' &&
        !RegExp(r'^yes\s+\(.*\bcopy:yes\b').hasMatch(rights)) {
      throw const FormatException('Cannot copy this PDF');
    }
    return pages;
  }

  /// Render the physical page only if Poppler established copy permission.
  static Future<Uint8List> originalForChat(String path, int page) async {
    await checkPage(path, page, forImage: true);
    return _render(path, page, 1600, jpeg: true);
  }

  static Future<List<Map<String, dynamic>>> recognize(
      String path, int page, List<double>? area,
      {Future<List<OcrLine>> Function(Uint8List)? external,
      Future<List<OcrLine>> Function(Uint8List)? localPpm}) async {
    if ((external == null) == (localPpm == null)) {
      throw ArgumentError('Choose exactly one OCR engine');
    }
    // Crop before OCR. P6 is an uncompressed, row-major RGB raster from
    // pdftoppm. Never accept a client-supplied raster or tool arguments.
    final rgb = await _render(path, page, 1920);
    final header = RegExp(r'^P6\s+(\d+)\s+(\d+)\s+255\n')
        .firstMatch(latin1.decode(rgb.sublist(0, rgb.length.clamp(0, 40))));
    if (header == null) throw const FormatException('Invalid raster');
    final w = int.parse(header[1]!), h = int.parse(header[2]!);
    final x = area == null ? 0 : (area[0] * w).ceil();
    final y = area == null ? 0 : (area[1] * h).ceil();
    final width = (area == null ? w : (area[2] * w).floor()) - x;
    final height = (area == null ? h : (area[3] * h).floor()) - y;
    if (width < 2 || height < 2 || rgb.length != header.end + w * h * 3) {
      throw const FormatException('Invalid crop');
    }
    var input = rgb;
    if (area != null) {
      final out = BytesBuilder()
        ..add(ascii.encode('P6\n$width $height\n255\n'));
      for (var i = 0; i < height; i++) {
        final offset = header.end + ((y + i) * w + x) * 3;
        out.add(Uint8List.sublistView(rgb, offset, offset + width * 3));
      }
      input = out.takeBytes();
    }
    // Only the cropped, newly encoded image is ever given to a remote engine.
    // It has no document metadata or hidden pixels outside the region.
    final raster = _Raster(input, x, y, width, height, w, h);
    if (localPpm != null) return raster.mapLines(await localPpm(input));
    return raster.mapLines(await external!(await raster.png()));
  }
}

class PdfBusy implements Exception {
  const PdfBusy();
}

class _Raster {
  final Uint8List ppm;
  final int x, y, width, height, pageWidth, pageHeight;
  const _Raster(this.ppm, this.x, this.y, this.width, this.height,
      this.pageWidth, this.pageHeight);
  img.Image _image() => img.Image.fromBytes(
      width: width,
      height: height,
      bytes: ppm.buffer,
      bytesOffset: ppm.offsetInBytes + ppm.length - width * height * 3,
      numChannels: 3);
  Future<Uint8List> png() =>
      Isolate.run(() => img.encodePng(_image(), level: 3));
  List<double> _box(Rect box) => box.isEmpty
      ? [0, 0, 0, 0]
      : [
          (x + box.left * width) / pageWidth,
          (y + box.top * height) / pageHeight,
          (x + box.right * width) / pageWidth,
          (y + box.bottom * height) / pageHeight,
        ];
  Future<List<Map<String, dynamic>>> mapLines(List<OcrLine> lines) =>
      Isolate.run(() => [
            for (final line in locateOnImage(_image(), lines))
              <String, dynamic>{
                'text': line.text,
                'box': _box(line.box),
                if (line.charBoxes.isNotEmpty)
                  'charBoxes': line.charBoxes.map(_box).toList()
              }
          ]);
}
