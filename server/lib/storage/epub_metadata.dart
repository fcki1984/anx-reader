import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

class ExtractedEpubMetadata {
  const ExtractedEpubMetadata({
    required this.title,
    required this.author,
    this.description,
    this.coverBytes,
    this.coverExt,
  });

  final String title;
  final String author;
  final String? description;
  final Uint8List? coverBytes;
  final String? coverExt;
}

/// Pure-Dart EPUB OPF metadata & cover extractor for Web / CLI book imports.
abstract final class EpubMetadataExtractor {
  static ExtractedEpubMetadata extract(
    Uint8List epubBytes, {
    required String fallbackFileName,
  }) {
    return _extract(InputMemoryStream(epubBytes), fallbackFileName);
  }

  static ExtractedEpubMetadata fromFile(String path, String fallbackFileName) {
    final stream = InputFileStream(path);
    try {
      return _extract(stream, fallbackFileName);
    } finally {
      stream.closeSync();
    }
  }

  static ExtractedEpubMetadata _extract(
      InputStream input, String fallbackFileName) {
    final fallbackTitle = p.basenameWithoutExtension(fallbackFileName);
    try {
      final archive = ZipDecoder().decodeStream(input);
      final filesByPath = <String, ArchiveFile>{};
      for (final file in archive.files) {
        if (!file.isFile) continue;
        final normalized = p.posix.normalize(file.name.replaceAll('\\', '/'));
        filesByPath[normalized] = file;
        filesByPath[normalized.toLowerCase()] = file;
      }

      String? opfPath;
      final containerFile = filesByPath['META-INF/container.xml'] ??
          filesByPath['meta-inf/container.xml'];
      if (containerFile != null && containerFile.size <= 1024 * 1024) {
        final doc = XmlDocument.parse(
          utf8.decode(containerFile.content as List<int>, allowMalformed: true),
        );
        for (final el in doc.findAllElements('rootfile')) {
          final fullPath = el.getAttribute('full-path');
          if (fullPath != null && fullPath.trim().isNotEmpty) {
            opfPath = p.posix.normalize(fullPath.trim().replaceAll('\\', '/'));
            break;
          }
        }
      }
      opfPath ??= archive.files
          .where((f) => f.isFile && f.name.toLowerCase().endsWith('.opf'))
          .map((f) => p.posix.normalize(f.name.replaceAll('\\', '/')))
          .firstOrNull;

      if (opfPath == null) {
        return ExtractedEpubMetadata(title: fallbackTitle, author: '');
      }

      final opfFile =
          filesByPath[opfPath] ?? filesByPath[opfPath.toLowerCase()];
      if (opfFile == null || opfFile.size > 8 * 1024 * 1024) {
        return ExtractedEpubMetadata(title: fallbackTitle, author: '');
      }

      final opfDoc = XmlDocument.parse(
        utf8.decode(opfFile.content as List<int>, allowMalformed: true),
      );
      final opfDir = p.posix.dirname(opfPath);

      String? firstLocalText(String localName) {
        for (final el in opfDoc.descendants.whereType<XmlElement>()) {
          if (el.name.local.toLowerCase() == localName) {
            final text = el.innerText.trim();
            if (text.isNotEmpty) return text;
          }
        }
        return null;
      }

      final title = firstLocalText('title') ?? fallbackTitle;
      final creators = <String>[];
      for (final el in opfDoc.descendants.whereType<XmlElement>()) {
        if (el.name.local.toLowerCase() == 'creator') {
          final text = el.innerText.trim();
          if (text.isNotEmpty && !creators.contains(text)) {
            creators.add(text);
          }
        }
      }
      final author = creators.join(', ');
      final description = firstLocalText('description');

      // Locate cover via EPUB3 properties="cover-image" or EPUB2 <meta name="cover" content="id">
      String? coverItemId;
      for (final el in opfDoc.descendants.whereType<XmlElement>()) {
        if (el.name.local.toLowerCase() == 'meta' &&
            el.getAttribute('name')?.toLowerCase() == 'cover') {
          coverItemId = el.getAttribute('content')?.trim();
          break;
        }
      }

      String? coverHref;
      String? coverMediaType;
      for (final el in opfDoc.descendants.whereType<XmlElement>()) {
        if (el.name.local.toLowerCase() != 'item') continue;
        final id = el.getAttribute('id')?.trim();
        final props =
            (el.getAttribute('properties') ?? '').split(RegExp(r'\s+'));
        final href = el.getAttribute('href')?.trim();
        final mediaType = el.getAttribute('media-type')?.trim();
        if (href == null || href.isEmpty) continue;
        if (props.contains('cover-image') ||
            (coverItemId != null && id == coverItemId)) {
          coverHref = href;
          coverMediaType = mediaType;
          break;
        }
      }

      // Fallback: manifest image whose id or href contains "cover"
      if (coverHref == null) {
        for (final el in opfDoc.descendants.whereType<XmlElement>()) {
          if (el.name.local.toLowerCase() != 'item') continue;
          final mediaType = el.getAttribute('media-type')?.toLowerCase() ?? '';
          if (!mediaType.startsWith('image/')) continue;
          final id = (el.getAttribute('id') ?? '').toLowerCase();
          final href = el.getAttribute('href')?.trim() ?? '';
          if (id.contains('cover') || href.toLowerCase().contains('cover')) {
            coverHref = href;
            coverMediaType = mediaType;
            break;
          }
        }
      }

      Uint8List? coverBytes;
      String? coverExt;
      if (coverHref != null) {
        final decodedHref = Uri.decodeComponent(coverHref);
        final resolved = opfDir == '.'
            ? p.posix.normalize(decodedHref)
            : p.posix.normalize(p.posix.join(opfDir, decodedHref));
        final coverFile =
            filesByPath[resolved] ?? filesByPath[resolved.toLowerCase()];
        if (coverFile != null && coverFile.size <= 16 * 1024 * 1024) {
          coverBytes = Uint8List.fromList(coverFile.content as List<int>);
          coverExt = _coverExtFrom(decodedHref, coverMediaType);
        }
      }

      return ExtractedEpubMetadata(
        title: title,
        author: author,
        description: description,
        coverBytes: coverBytes,
        coverExt: coverExt,
      );
    } catch (_) {
      return ExtractedEpubMetadata(title: fallbackTitle, author: '');
    }
  }

  static String _coverExtFrom(String href, String? mediaType) {
    final ext = p.posix.extension(href).toLowerCase();
    if (ext == '.jpg' || ext == '.jpeg' || ext == '.png' || ext == '.webp') {
      return ext;
    }
    return switch (mediaType?.toLowerCase()) {
      'image/jpeg' || 'image/jpg' => '.jpg',
      'image/webp' => '.webp',
      _ => '.png',
    };
  }
}
