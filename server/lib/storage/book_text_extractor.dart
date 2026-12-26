import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

class ExtractedPassage {
  const ExtractedPassage({
    required this.chapter,
    required this.locator,
    required this.body,
    required this.sectionIndex,
    required this.sectionTotal,
  });

  final String chapter;
  final String locator;
  final String body;
  final int sectionIndex;
  final int sectionTotal;
}

/// Pure-Dart full-text passage extractor for EPUB, PDF, and TXT/Markdown books,
/// feeding SQLite FTS5 indexing and spoiler-safe AI context retrieval.
abstract final class BookTextExtractor {
  static const int maxFileBytes = 128 * 1024 * 1024;
  static const int maxTotalChars = 2500000;
  static const int chunkChars = 1200;

  static Future<List<ExtractedPassage>> extractFile({
    required String filePath,
    required String format,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) return const [];
    final stat = await file.stat();
    if (stat.size <= 0 || stat.size > maxFileBytes) return const [];

    final fmt = format.toLowerCase().trim();
    try {
      if (fmt == 'epub') {
        return extractEpubBytes(await file.readAsBytes());
      }
      if (fmt == 'pdf') {
        return extractPdfBytes(await file.readAsBytes());
      }
      if (fmt == 'txt' || fmt == 'md' || fmt == 'markdown') {
        final raw = utf8.decode(await file.readAsBytes(), allowMalformed: true);
        return extractPlainText(raw);
      }
    } catch (_) {
      // Never fail server operations on malformed/encrypted books.
    }
    return const [];
  }

  static List<ExtractedPassage> extractEpubBytes(Uint8List bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final filesByPath = <String, ArchiveFile>{};
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final normalized = p.posix.normalize(f.name.replaceAll('\\', '/'));
      filesByPath[normalized] = f;
      filesByPath[normalized.toLowerCase()] = f;
    }

    String? opfPath;
    final container = filesByPath['META-INF/container.xml'] ??
        filesByPath['meta-inf/container.xml'];
    if (container != null) {
      try {
        final doc = XmlDocument.parse(
          utf8.decode(container.content as List<int>, allowMalformed: true),
        );
        for (final el in doc.findAllElements('rootfile')) {
          final fp = el.getAttribute('full-path')?.trim();
          if (fp != null && fp.isNotEmpty) {
            opfPath = p.posix.normalize(fp.replaceAll('\\', '/'));
            break;
          }
        }
      } catch (_) {}
    }
    opfPath ??= archive.files
        .where((f) => f.isFile && f.name.toLowerCase().endsWith('.opf'))
        .map((f) => p.posix.normalize(f.name.replaceAll('\\', '/')))
        .firstOrNull;
    if (opfPath == null) return const [];

    final opfFile = filesByPath[opfPath] ?? filesByPath[opfPath.toLowerCase()];
    if (opfFile == null) return const [];

    final opfDoc = XmlDocument.parse(
      utf8.decode(opfFile.content as List<int>, allowMalformed: true),
    );
    final opfDir = p.posix.dirname(opfPath);

    final manifestById = <String, ({String href, String mediaType})>{};
    for (final el in opfDoc.descendants.whereType<XmlElement>()) {
      if (el.name.local.toLowerCase() != 'item') continue;
      final id = el.getAttribute('id')?.trim();
      final href = el.getAttribute('href')?.trim();
      final mt = (el.getAttribute('media-type') ?? '').toLowerCase();
      if (id != null && id.isNotEmpty && href != null && href.isNotEmpty) {
        manifestById[id] = (href: href, mediaType: mt);
      }
    }

    final spineHrefs = <String>[];
    for (final el in opfDoc.descendants.whereType<XmlElement>()) {
      if (el.name.local.toLowerCase() != 'itemref') continue;
      final idref = el.getAttribute('idref')?.trim();
      if (idref == null) continue;
      final item = manifestById[idref];
      if (item == null) continue;
      final decoded = _safeDecodeUri(item.href);
      final resolved = opfDir == '.'
          ? p.posix.normalize(decoded)
          : p.posix.normalize(p.posix.join(opfDir, decoded));
      spineHrefs.add(resolved);
    }

    if (spineHrefs.isEmpty) return const [];

    final out = <ExtractedPassage>[];
    var totalChars = 0;
    final totalSections = spineHrefs.length;

    for (var sIdx = 0; sIdx < spineHrefs.length; sIdx++) {
      if (totalChars >= maxTotalChars) break;
      final href = spineHrefs[sIdx];
      final file = filesByPath[href] ?? filesByPath[href.toLowerCase()];
      if (file == null) continue;
      final html = utf8.decode(file.content as List<int>, allowMalformed: true);
      final extracted = _extractHtmlTextAndTitle(html);
      final chapterTitle = extracted.title.isNotEmpty
          ? extracted.title
          : '第 ${sIdx + 1} 节';
      final body = extracted.body;
      if (body.isEmpty) continue;

      for (final chunk in _splitChunks(body, chunkChars)) {
        if (totalChars >= maxTotalChars) break;
        totalChars += chunk.length;
        out.add(
          ExtractedPassage(
            chapter: chapterTitle,
            locator: href,
            body: chunk,
            sectionIndex: sIdx,
            sectionTotal: totalSections,
          ),
        );
      }
    }
    return out;
  }

  /// Best-effort PDF text extractor handling uncompressed and FlateDecode
  /// content streams with `Tj` / `TJ` string operators (produces Flutter/Web
  /// compatible `epubcfi(/6/<page*2>)` locators).
  static List<ExtractedPassage> extractPdfBytes(Uint8List bytes) {
    final latin = latin1.decode(bytes);
    final streamRe = RegExp(
      r'<<(.*?)>>\s*stream\r?\n([\s\S]*?)\r?\n?endstream',
      dotAll: true,
    );

    final pagesText = <String>[];
    for (final m in streamRe.allMatches(latin)) {
      final dict = m.group(1) ?? '';
      final rawStream = m.group(2) ?? '';
      if (rawStream.isEmpty) continue;

      String decodedStream;
      if (dict.contains('/FlateDecode')) {
        try {
          final compressed = Uint8List.fromList(latin1.encode(rawStream));
          final inflated = ZLibDecoder().decodeBytes(compressed);
          decodedStream = latin1.decode(inflated);
        } catch (_) {
          continue;
        }
      } else if (dict.contains('/Filter')) {
        continue;
      } else {
        decodedStream = rawStream;
      }

      if (!decodedStream.contains('Tj') && !decodedStream.contains('TJ')) {
        continue;
      }
      final text = _extractPdfTextOperators(decodedStream);
      if (text.length >= 4) {
        pagesText.add(text);
      }
    }

    if (pagesText.isEmpty) return const [];
    final out = <ExtractedPassage>[];
    final totalPages = pagesText.length;
    var totalChars = 0;

    for (var i = 0; i < pagesText.length; i++) {
      if (totalChars >= maxTotalChars) break;
      final pageNum = i + 1;
      final locator = 'epubcfi(/6/${pageNum * 2})';
      for (final chunk in _splitChunks(pagesText[i], chunkChars)) {
        if (totalChars >= maxTotalChars) break;
        totalChars += chunk.length;
        out.add(
          ExtractedPassage(
            chapter: '第 $pageNum 页',
            locator: locator,
            body: chunk,
            sectionIndex: i,
            sectionTotal: totalPages,
          ),
        );
      }
    }
    return out;
  }

  static List<ExtractedPassage> extractPlainText(String raw) {
    final normalized = raw.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return const [];
    final chunks = _splitChunks(normalized, chunkChars);
    final total = chunks.length;
    final out = <ExtractedPassage>[];
    var totalChars = 0;
    for (var i = 0; i < chunks.length; i++) {
      if (totalChars >= maxTotalChars) break;
      totalChars += chunks[i].length;
      out.add(
        ExtractedPassage(
          chapter: '段落 ${i + 1}',
          locator: 'txt:section:$i',
          body: chunks[i],
          sectionIndex: i,
          sectionTotal: total,
        ),
      );
    }
    return out;
  }

  static String _safeDecodeUri(String href) {
    try {
      return Uri.decodeComponent(href);
    } catch (_) {
      return href;
    }
  }

  static ({String title, String body}) _extractHtmlTextAndTitle(String html) {
    var title = '';
    final h1Match = RegExp(
      r'<h[12][^>]*>([\s\S]*?)</h[12]>',
      caseSensitive: false,
    ).firstMatch(html);
    if (h1Match != null) {
      title = _stripTags(h1Match.group(1) ?? '');
    }
    if (title.isEmpty) {
      final titleMatch = RegExp(
        r'<title[^>]*>([\s\S]*?)</title>',
        caseSensitive: false,
      ).firstMatch(html);
      if (titleMatch != null) {
        title = _stripTags(titleMatch.group(1) ?? '');
      }
    }

    var bodyHtml = html;
    final bodyMatch = RegExp(
      r'<body[^>]*>([\s\S]*?)</body>',
      caseSensitive: false,
    ).firstMatch(html);
    if (bodyMatch != null) {
      bodyHtml = bodyMatch.group(1) ?? html;
    }

    bodyHtml = bodyHtml
        .replaceAll(
          RegExp(r'<(script|style|noscript)[^>]*>[\s\S]*?</\1>',
              caseSensitive: false),
          ' ',
        )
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
    var text = input.replaceAll(RegExp(r'<[^>]+>'), '');
    text = text
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
    text = text.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code != null ? String.fromCharCode(code) : '';
    });
    text = text.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code != null ? String.fromCharCode(code) : '';
    });
    return text
        .replaceAll(RegExp(r'[ \t\f\v]+'), ' ')
        .replaceAll(RegExp(r' *\n+ *'), '\n')
        .trim();
  }

  static String _extractPdfTextOperators(String stream) {
    final buf = StringBuffer();
    final btRe = RegExp(r'BT([\s\S]*?)ET', dotAll: true);
    final strRe = RegExp(r'\(([^()\\]*(?:\\.[^()\\]*)*)\)');

    for (final bt in btRe.allMatches(stream)) {
      final block = bt.group(1) ?? '';
      var wroteLine = false;
      for (final s in strRe.allMatches(block)) {
        final raw = s.group(1) ?? '';
        final unescaped = raw
            .replaceAll(r'\n', '\n')
            .replaceAll(r'\r', ' ')
            .replaceAll(r'\t', ' ')
            .replaceAll(r'\(', '(')
            .replaceAll(r'\)', ')')
            .replaceAll(r'\\', r'\');
        final cleaned = unescaped.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f]'), '');
        if (cleaned.trim().isNotEmpty) {
          if (wroteLine) buf.write(' ');
          buf.write(cleaned.trim());
          wroteLine = true;
        }
      }
      if (wroteLine) buf.write('\n');
    }
    return buf.toString().trim();
  }

  static List<String> _splitChunks(String text, int maxLen) {
    if (text.length <= maxLen) return [text];
    final out = <String>[];
    final lines = text.split('\n');
    final cur = StringBuffer();
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (cur.length + trimmed.length + 1 > maxLen && cur.isNotEmpty) {
        out.add(cur.toString().trim());
        cur.clear();
      }
      if (trimmed.length > maxLen) {
        for (var i = 0; i < trimmed.length; i += maxLen) {
          final end = (i + maxLen < trimmed.length) ? i + maxLen : trimmed.length;
          out.add(trimmed.substring(i, end));
        }
      } else {
        if (cur.isNotEmpty) cur.write('\n');
        cur.write(trimmed);
      }
    }
    if (cur.isNotEmpty) out.add(cur.toString().trim());
    return out;
  }
}
