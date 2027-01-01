import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/epub_extractor.dart' show epubDomResourceLimit;
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'fb2_document.dart';
import 'pdf_corrections.dart';
import 'pdf_tools.dart';

class ExtractedPassage {
  const ExtractedPassage({
    required this.chapter,
    required this.locator,
    required this.body,
    required this.sectionIndex,
    required this.sectionTotal,
    this.continuesPrevious = false,
  });

  final String chapter;
  final String locator;
  final String body;
  final int sectionIndex;
  final int sectionTotal;

  /// Only a hard split of one line. A new paragraph still needs a separator.
  final bool continuesPrevious;
}

// Keep a readable label for older readers on continuation rows. The first
// row of each long section remains authoritative, including its whole title.
String chapterPreview(String title) =>
    '${String.fromCharCodes(title.runes.take(255))}…';

/// Full-text passage extractor for EPUB, FB2, unprotected Kindle, PDF and TXT/Markdown,
/// feeding SQLite FTS5 indexing and spoiler-safe AI context retrieval.
abstract final class BookTextExtractor {
  static const formatsSql =
      "lower(b.format) IN ('pdf','epub','fb2','fb2.zip','mobi','azw3','txt','md','markdown')";
  static const int chunkChars = 1200;

  static Future<List<ExtractedPassage>> extractFile({
    required String filePath,
    required String format,
    PdfReadingText pdfText = const PdfReadingText(),
  }) =>
      passages(
        filePath: filePath,
        format: format,
        pdfText: pdfText,
      ).toList();

  static Stream<ExtractedPassage> passages({
    required String filePath,
    required String format,
    PdfReadingText pdfText = const PdfReadingText(),
    void Function()? onLimit,
    void Function(String reason)? onError,
    void Function(int page, int total, String reason)? onPdfGap,
  }) async* {
    final file = File(filePath);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      onError?.call('unavailable');
      return;
    }
    if (stat.size <= 0) return;
    final fmt = format.toLowerCase().trim();
    if (fmt == 'pdf') {
      try {
        await for (final batch in PdfTools.textBatches(filePath)) {
          for (final p in _extractPdf(
              batch.pages, batch.first, batch.total, pdfText, onPdfGap)) {
            yield p;
          }
        }
      } on FormatException catch (error) {
        if (error.message != 'PDF tool output limit exceeded') rethrow;
        onLimit?.call();
        onError?.call('pdfLimit');
      }
      return;
    }
    final fb2 = fmt == 'fb2' || fmt == 'fb2.zip';
    final mobi = fmt == 'mobi' || fmt == 'azw3';
    var limited = false;
    void limit() {
      limited = true;
      onLimit?.call();
      onError?.call('epubLimit');
    }

    Directory? converted;
    try {
      if (fb2) {
        await for (final passage in _fb2(file)) {
          yield passage;
        }
        return;
      }
      if (mobi || fmt == 'epub') {
        if (mobi) {
          converted = await Directory.systemTemp.createTemp('anx-mobi-');
          filePath = await _convertMobi(file, converted);
        }
        final input = InputFileStream(filePath);
        try {
          for (final passage
              in _epub(input, onLimit: limit, onError: onError, mobi: mobi)) {
            yield passage;
          }
        } finally {
          input.closeSync();
        }
      } else if (fmt == 'txt' || fmt == 'md' || fmt == 'markdown') {
        final total = await _plainFile(file).length;
        var index = 0;
        await for (final chunk in _plainFile(file)) {
          yield _plainPassage(chunk, index++, total);
        }
      }
    } on Fb2Unavailable {
      onError?.call('fb2Unavailable');
    } on FileSystemException {
      onError?.call('read');
    } on Exception {
      if (!limited) onError?.call(mobi ? 'kindle' : 'format');
    } finally {
      if (converted != null) await converted.delete(recursive: true);
    }
  }

  // Only process a local, unprotected Palm database. Hybrid files can have a
  // second MOBI header, so check both editions before starting the converter.
  static void validateMobi(File file) {
    const invalid = FormatException('Unsupported MOBI');
    final input = file.openSync();
    try {
      final header = input.readSync(78);
      if (header.length != 78 ||
          String.fromCharCodes(header, 60, 68) != 'BOOKMOBI') throw invalid;
      final count = ByteData.sublistView(header).getUint16(76);
      if (count < 2) throw invalid;
      final table = ByteData.sublistView(input.readSync(8 * count));
      if (table.lengthInBytes != count * 8) throw invalid;
      final size = input.lengthSync();
      var previous = 78 + 8 * count - 1;
      for (var i = 0; i < count; i++) {
        final offset = table.getUint32(i * 8);
        if (offset <= previous || offset > size) throw invalid;
        previous = offset;
        final end = i + 1 == count ? size : table.getUint32((i + 1) * 8);
        if (end - offset < 20) {
          if (i == 0) throw invalid;
          continue;
        }
        input.setPositionSync(offset);
        final data = input.readSync(20);
        if (data.length < 20 || String.fromCharCodes(data, 16, 20) != 'MOBI') {
          if (i == 0) throw invalid;
          continue;
        }
        final palmDoc = ByteData.sublistView(data);
        if (palmDoc.getUint16(12) != 0 ||
            (i == 0 && !const {1, 2, 17480}.contains(palmDoc.getUint16(0)))) {
          throw invalid;
        }
      }
    } finally {
      input.closeSync();
    }
  }

  static Future<String> _convertMobi(File file, Directory output) async {
    validateMobi(file);
    final process = await Process.start(
        'prlimit',
        [
          '--as=${512 << 20}',
          '--fsize=${256 << 20}',
          '--cpu=30',
          '--core=0',
          '--',
          'mobitool',
          '-e',
          '-o',
          output.path,
          file.absolute.path,
        ],
        workingDirectory: output.path,
        includeParentEnvironment: false,
        environment: {
          for (final key in ['PATH', 'LD_LIBRARY_PATH', 'LANG'])
            if (Platform.environment.containsKey(key))
              key: Platform.environment[key]!,
        });
    final timer = Timer(
        const Duration(seconds: 45), () => process.kill(ProcessSignal.sigkill));
    try {
      await Future.wait([
        process.stdin.close(),
        process.stdout.drain<void>(),
        process.stderr.drain<void>()
      ]);
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    } finally {
      await process.exitCode;
      timer.cancel();
    }
    if (await process.exitCode != 0) {
      throw const FormatException('Unsupported MOBI');
    }
    return p.join(output.path, '${p.basenameWithoutExtension(file.path)}.epub');
  }

  static List<int> _zipBytes(InputStream input, ZipFileHeader entry) {
    if (entry.compressedSize <= 0 ||
        entry.uncompressedSize <= 0 ||
        entry.generalPurposeBitFlag & 1 != 0 ||
        !const {0, 8}.contains(entry.compressionMethod)) {
      throw const FormatException('Unsupported ZIP entry');
    }
    input.position = entry.localHeaderOffset;
    final file = ZipFile(entry)
      ..read(input, verify: true)
      ..verify = true
      ..throwOnError = true;
    if (file.flags & 1 != 0 ||
        file.uncompressedSize != entry.uncompressedSize ||
        (file.compressionMethod != CompressionType.none &&
            file.compressionMethod != CompressionType.deflate))
      throw const FormatException('Invalid ZIP entry');
    // archive enforces the declared output size while inflating and checks CRC.
    return file.readBytes();
  }

  static Stream<ExtractedPassage> _fb2(File file) async* {
    var section = -1, total = 0;
    var title = '';
    var chunks = _PlainChunks();
    ExtractedPassage passage(_TextChunk part, {bool last = false}) => ExtractedPassage(
        chapter: title.isEmpty ? '第 ${section + 1} 节' : title,
        // The reader constructs section XHTML in memory. An XML offset
        // is not a CFI into that generated document.
        locator: '',
        body: last ? part.body.trimRight() : part.body,
        continuesPrevious: part.continuesPrevious,
        sectionIndex: section,
        sectionTotal: total);
    await for (final row in Fb2Document.sections(file)) {
      if (section != row.index) {
        for (final part in chunks.finish()) {
          yield passage(part, last: true);
        }
        chunks = _PlainChunks();
        section = row.index;
        total = row.total;
        title = row.title;
      }
      for (final part in chunks.add(row.text)) {
        yield passage(part);
      }
    }
    for (final part in chunks.finish()) {
      yield passage(part, last: true);
    }
  }

  static List<ExtractedPassage> extractEpubBytes(Uint8List bytes) =>
      _epub(InputMemoryStream(bytes)).toList();

  static Iterable<ExtractedPassage> _epub(InputStream input,
      {void Function()? onLimit,
      void Function(String)? onError,
      bool mobi = false}) sync* {
    final directory = ZipDirectory();
    final entries = <String, ZipFileHeader>{};
    var count = 0;
    for (final entry in directory.headers(input, verify: true, files: false)) {
      if (++count > 100000 ||
          directory.centralDirectorySize > 32 << 20 ||
          directory.totalCentralDirectoryEntries > 100000) {
        throw const FormatException('EPUB directory too large');
      }
      final name = p.posix.normalize(entry.filename.replaceAll('\\', '/'));
      final mode = (entry.externalFileAttributes >> 16) & 0xf000;
      if (name.length > 4096 ||
          name == '..' ||
          name.startsWith('/') ||
          name.startsWith('../') ||
          name.contains('\x00') ||
          (mode != 0 && mode != 0x8000)) continue;
      entry.extraField = null;
      entry.fileComment = '';
      entries[name] = entry;
      entries.putIfAbsent(name.toLowerCase(), () => entry);
    }

    // One spine resource is live at a time. Images are never decompressed,
    // and earlier chapters do not consume the next chapter's DOM allowance.
    String? read(String path, {int limit = epubDomResourceLimit}) {
      final entry = entries[path] ?? entries[path.toLowerCase()];
      if (entry == null ||
          entry.uncompressedSize > limit ||
          entry.compressedSize > limit) return null;
      return utf8.decode(_zipBytes(input, entry), allowMalformed: true);
    }

    final container = read('META-INF/container.xml', limit: 1 << 20);
    String? opf;
    if (container != null) {
      final roots = XmlDocument.parse(container)
          .descendantElements
          .where((e) => e.name.local == 'rootfile');
      opf = (roots
                  .where((e) =>
                      e.getAttribute('media-type') ==
                      'application/oebps-package+xml')
                  .firstOrNull ??
              roots.firstOrNull)
          ?.getAttribute('full-path');
    }
    opf ??= entries.keys
        .where((name) => name.toLowerCase().endsWith('.opf'))
        .firstOrNull;
    if (opf == null) {
      onError?.call('format');
      return;
    }
    final package = read(opf);
    // Bound node count as well as bytes before constructing the XML tree.
    if (package == null ||
        '<'.allMatches(package).take(200001).length > 200000) {
      onError?.call('format');
      return;
    }
    final root = XmlDocument.parse(package).rootElement;
    final manifest =
        root.childElements.where((e) => e.name.local == 'manifest').firstOrNull;
    final spine =
        root.childElements.where((e) => e.name.local == 'spine').firstOrNull;
    if (manifest == null || spine == null) {
      onError?.call('format');
      return;
    }
    final items = {
      for (final item in manifest.childElements)
        if (item.name.local == 'item' && item.getAttribute('id') != null)
          item.getAttribute('id')!: item,
    };
    final refs = spine.childElements.toList();
    final gaps = <int>[], oversized = <int>[];
    void skip(int index, {bool tooLarge = false}) {
      (tooLarge ? oversized : gaps).add(index + 1);
      onLimit?.call();
    }

    for (final (index, ref) in refs.indexed) {
      if (ref.name.local != 'itemref') continue;
      final item = items[ref.getAttribute('idref')];
      final href = item?.getAttribute('href');
      if (item == null || href == null || href.length > 4096) {
        skip(index);
        continue;
      }
      final type = item.getAttribute('media-type')?.toLowerCase();
      if (type != null && !type.contains('html')) continue;
      if (item
              .getAttribute('properties')
              ?.split(RegExp(r'\s+'))
              .contains('nav') ==
          true) continue;
      try {
        final uri = Uri(path: opf).resolve(href);
        if (uri.hasScheme || uri.hasAuthority)
          throw const FormatException('External resource');
        final name = uri.pathSegments.join('/');
        final html = read(name);
        if (html == null) {
          // A present entry was rejected by the per-resource size check.
          skip(index,
              tooLarge: entries.containsKey(name) ||
                  entries.containsKey(name.toLowerCase()));
          continue;
        }
        final extracted = _extractHtmlTextAndTitle(html);
        final title =
            extracted.title.isEmpty ? '第 ${index + 1} 节' : extracted.title;
        if (extracted.body.isEmpty) continue;
        for (final chunk in _splitChunks(extracted.body, chunkChars)) {
          yield ExtractedPassage(
            chapter: title,
            // A converted EPUB path is not a locator in the original MOBI.
            locator: mobi ? '' : name,
            body: chunk.body,
            continuesPrevious: chunk.continuesPrevious,
            sectionIndex: index,
            sectionTotal: refs.length,
          );
        }
      } on StackOverflowError {
        // Deeply malformed markup should not discard later chapters.
        skip(index);
      } on Exception {
        // Keep later chapters searchable after a missing or damaged item.
        skip(index);
      }
    }
    if (gaps.isNotEmpty || oversized.isNotEmpty) {
      onError?.call('epubSections:${gaps.join(",")}:${oversized.join(",")}');
    }
  }

  static final _letterOrNumber = RegExp(r'[\p{L}\p{N}]', unicode: true);

  static Iterable<ExtractedPassage> _extractPdf(
      List<String> pagesText,
      int firstPage,
      int totalPages,
      PdfReadingText pdfText,
      void Function(int page, int total, String reason)? onGap) sync* {
    for (var i = 0; i < pagesText.length; i++) {
      final pageNum = firstPage + i;
      final locator = 'epubcfi(/6/${pageNum * 2})';
      final text = pdfText.page(pageNum, pagesText[i]);
      final chars = _letterOrNumber.allMatches(text).take(10).length;
      if (chars < 10) {
        onGap?.call(
            pageNum,
            totalPages,
            chars == 0 && pdfText.partialPages.contains(pageNum)
                ? 'partial'
                : chars == 0
                    ? 'empty'
                    : 'sparse');
        // The coverage report counts letters and numbers. A page may still
        // have readable content such as math symbols for literal search.
        if (text.isEmpty) continue;
      }
      for (final chunk in _splitChunks(text, chunkChars)) {
        yield ExtractedPassage(
            chapter: '第 $pageNum 页',
            locator: locator,
            body: chunk.body,
            continuesPrevious: chunk.continuesPrevious,
            sectionIndex: pageNum - 1,
            sectionTotal: totalPages);
      }
    }
  }

  // Count without retaining text, then stream again so each published row has
  // its true total. Both reads use the same immutable blob in the worker.
  static Stream<_TextChunk> _plainFile(File file) async* {
    final chunks = _PlainChunks();
    await for (final part in file.openRead().transform(utf8.decoder)) {
      yield* Stream.fromIterable(chunks.add(part));
    }
    yield* Stream.fromIterable(chunks.finish());
  }

  static ExtractedPassage _plainPassage(
          _TextChunk chunk, int index, int total) =>
      ExtractedPassage(
        chapter: '段落 ${index + 1}',
        locator: 'txt:section:$index',
        body: chunk.body,
        continuesPrevious: chunk.continuesPrevious,
        sectionIndex: index,
        sectionTotal: total,
      );

  static List<ExtractedPassage> extractPlainText(String raw) {
    final chunks = _PlainChunks();
    final rows = [...chunks.add(raw), ...chunks.finish()];
    return [
      for (final (i, row) in rows.indexed) _plainPassage(row, i, rows.length)
    ];
  }

  static ({String title, String body}) _extractHtmlTextAndTitle(String html) {
    // Match opening and closing tags separately. Repeated unclosed tags
    // must not trigger a scan to the end of the document for every opener.
    String? element(String name) {
      final open =
          RegExp('<$name' r'\b[^<>]*>', caseSensitive: false).firstMatch(html);
      if (open == null) return null;
      final close = RegExp('</$name>', caseSensitive: false)
          .allMatches(html, open.end)
          .firstOrNull;
      return close == null ? null : html.substring(open.end, close.start);
    }

    var title = _stripTags(element('h[12]') ?? '');
    if (title.isEmpty) title = _stripTags(element('title') ?? '');
    var bodyHtml = element('body') ?? html;
    final visible = StringBuffer();
    var start = 0;
    String? hidden;
    for (final tag in RegExp(r'<(/?)(script|style|noscript)\b[^<>]*>',
            caseSensitive: false)
        .allMatches(bodyHtml)) {
      final name = tag.group(2)!.toLowerCase();
      if (tag.group(1)!.isEmpty && hidden == null) {
        visible.write(bodyHtml.substring(start, tag.start));
        visible.write(' ');
        start = tag.end;
        if (!tag.group(0)!.endsWith('/>')) hidden = name;
      } else if (tag.group(1) == '/' && name == hidden) {
        start = tag.end;
        hidden = null;
      }
    }
    if (start > 0) {
      if (hidden == null) visible.write(bodyHtml.substring(start));
      bodyHtml = visible.toString();
    }
    bodyHtml = bodyHtml
        .replaceAll(
          RegExp(r'</(p|div|h[1-6]|li|blockquote|br|tr|section|article)\s*>',
              caseSensitive: false),
          '\n',
        )
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');

    final plain = _stripTags(bodyHtml);
    return (title: title.trim(), body: plain);
  }

  static String _stripTags(String input) {
    // A data URI or comment can make a single tag several MiB long.
    // Avoid a regular-expression backtracking frame per character.
    final out = StringBuffer();
    var start = 0, open = -1;
    for (final m in RegExp(r'[<>]').allMatches(input)) {
      if (input.codeUnitAt(m.start) == 60) {
        open = m.start;
      } else if (open >= 0 && m.start > open + 1) {
        out.write(input.substring(start, open));
        start = m.end;
        open = -1;
      }
    }
    out.write(input.substring(start));
    var text = out
        .toString()
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
    text = text.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]{1,8});'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code != null && code <= 0x10ffff ? String.fromCharCode(code) : '';
    });
    text = text.replaceAllMapped(RegExp(r'&#(\d{1,8});'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code != null && code <= 0x10ffff ? String.fromCharCode(code) : '';
    });
    // Scan padding once. Keep ordinary single spaces in place.
    bool space(int c) => c == 32 || (c >= 9 && c <= 12);
    final plain = StringBuffer();
    start = 0;
    for (var i = 0; i < text.length;) {
      final first = i++;
      if (!space(text.codeUnitAt(first))) continue;
      var newline = text.codeUnitAt(first) == 10;
      while (i < text.length && space(text.codeUnitAt(i))) {
        if (text.codeUnitAt(i++) == 10) newline = true;
      }
      if (i == first + 1 && (newline || text.codeUnitAt(first) == 32)) continue;
      plain.write(text.substring(start, first));
      plain.write(newline ? '\n' : ' ');
      start = i;
    }
    if (start == 0) return text.trim();
    plain.write(text.substring(start));
    return plain.toString().trim();
  }

  static List<_TextChunk> _splitChunks(String text, int maxLen) {
    if (text.length <= maxLen) return [(body: text, continuesPrevious: false)];
    final out = <_TextChunk>[];
    final lines = text.split('\n');
    final cur = StringBuffer();
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (cur.length + trimmed.length + 1 > maxLen && cur.isNotEmpty) {
        out.add((body: cur.toString().trim(), continuesPrevious: false));
        cur.clear();
      }
      if (trimmed.length > maxLen) {
        for (var i = 0; i < trimmed.length;) {
          var end = math.min(i + maxLen, trimmed.length);
          if (end < trimmed.length &&
              trimmed.codeUnitAt(end) & 0xfc00 == 0xdc00) end--;
          out.add((body: trimmed.substring(i, end), continuesPrevious: i > 0));
          i = end;
        }
      } else {
        if (cur.isNotEmpty) cur.write('\n');
        cur.write(trimmed);
      }
    }
    if (cur.isNotEmpty)
      out.add((body: cur.toString().trim(), continuesPrevious: false));
    return out;
  }
}

typedef _TextChunk = ({String body, bool continuesPrevious});

/// Retain at most one unfinished chunk between UTF-8 reads, even when a
/// chapter consists of a single line. Prefer a real paragraph boundary.
class _PlainChunks {
  String _pending = '';
  bool _continued = false;
  bool _cr = false;

  Iterable<_TextChunk> add(String raw) sync* {
    if (_cr) raw = '\r$raw';
    _cr = raw.endsWith('\r');
    if (_cr) raw = raw.substring(0, raw.length - 1);
    final text = _pending + raw.replaceAll('\r\n', '\n');
    const size = BookTextExtractor.chunkChars;
    var start = 0;
    while (text.length - start > size) {
      final window = text.substring(start, start + size + 1);
      final newline = window.lastIndexOf('\n');
      var end = newline == -1 ? size : newline;
      if (window.codeUnitAt(end) & 0xfc00 == 0xdc00) end--;
      final body = window.substring(0, end);
      if (body.trim().isNotEmpty)
        yield (body: body, continuesPrevious: _continued);
      _continued = newline == -1;
      start += end + (newline == -1 ? 0 : 1);
    }
    _pending = text.substring(start);
  }

  Iterable<_TextChunk> finish() sync* {
    if (_pending.trim().isNotEmpty) {
      yield (body: _pending, continuesPrevious: _continued);
    }
  }
}
