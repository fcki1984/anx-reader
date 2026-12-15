import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:archive/archive_io.dart';
import 'package:xml/xml.dart';

/// The TXT importer stores each line as a direct child of the XHTML body.
/// Build navigation into those same elements. Rewriting the spine would
/// invalidate saved positions, selections, annotations and cached translations.
class TxtOutline {
  TxtOutline._(this.original, this.rule, this.followGlobal, this._headings);

  final List<TocItem> original;
  final ChapterSplitRule rule;
  final bool followGlobal;
  final List<_Heading> _headings;

  bool get matched => _headings.isNotEmpty;

  // Retain ordinary section navigation if the current rule agrees with the
  // imported contents. This also covers a book with no matching headings.
  late final bool customNavigation = matched &&
      (_headings.length != original.length ||
          _headings.indexed.any((row) =>
              row.$2.spine != row.$1 ||
              row.$2.block != 0 ||
              row.$2.label != original[row.$1].label));

  late final List<TocItem> items =
      customNavigation ? [for (final h in _headings) h.item] : original;

  static String _key(Book book) =>
      'localTxtOutline.${book.id}.${book.md5 ?? book.filePath}';

  // Two panes may be looking at the same book, at different CFIs.
  static final _changes = StreamController<(String, TxtOutline)>.broadcast();
  static Stream<TxtOutline> changesFor(Book book) =>
      _changes.stream.where((event) => event.$1 == _key(book)).map((e) => e.$2);

  Future<void> apply(Book book) async {
    if (!matched && !followGlobal) throw StateError('No matching headings');
    final key = _key(book);
    final prefs = Prefs().prefs;
    final ok = followGlobal
        ? await prefs.remove(key)
        : await prefs.setString(key, rule.id);
    if (!ok) throw StateError('Could not save this chapter rule');
    _changes.add((key, this));
  }

  static Future<TxtOutline?> open(Book book, List<TocItem> original) async {
    // Native EPUBs normally exit here without opening the ZIP. A matching
    // filename alone is insufficient to identify an Anx TXT conversion.
    if (!book.filePath.toLowerCase().endsWith('.epub') ||
        original.isEmpty ||
        !original.first.href.endsWith('xhtml/0.xhtml')) {
      return null;
    }
    final saved = Prefs().prefs.getString(_key(book));
    final custom = Prefs()
        .allChapterSplitRules
        .where((r) => r.id == saved && r.evaluateSamples().isValid)
        .firstOrNull;
    return _load(book.fileFullPath, original, custom);
  }

  Future<TxtOutline?> preview(Book book, ChapterSplitRule? selected) =>
      _load(book.fileFullPath, original, selected);

  static Future<TxtOutline?> _load(
      String path, List<TocItem> original, ChapterSplitRule? selected) {
    final active = selected ?? Prefs().activeChapterSplitRule;
    return Isolate.run(() {
      final rows = _readHeadings(path, original, active.buildRegExp());
      return rows == null
          ? null
          : TxtOutline._(original, active, selected == null, rows);
    });
  }

  // The first visible line can be either a point CFI or the start of a
  // range with a shared path, e.g. !/4,/6/1:0,/8/1:23.
  static final _locator =
      RegExp(r'^epubcfi\(/6/(\d+)(?:\[[^\]]*\])?!/4,?/(\d+)');

  // A chapter can begin in the middle of a page. Keep a tapped entry
  // selected while the same page still contains that heading so repeated
  // next/previous actions can advance through several short chapters.
  TocItem? at(String cfi, {int offset = 0, String? preferredHref}) {
    if (!customNavigation) return null;
    final match = _locator.firstMatch(cfi);
    if (match == null) return null;
    final spine = int.parse(match[1]!) ~/ 2 - 1;
    var block = int.parse(match[2]!) ~/ 2 - 1;
    if (preferredHref != null && cfi.contains('!/4,')) {
      final target = _locator.firstMatch(preferredHref);
      final last = cfi.lastIndexOf(',');
      final lastBlock = RegExp(r'^,/(\d+)').firstMatch(cfi.substring(last));
      if (target != null && lastBlock != null && target[1] == match[1]) {
        final chosen = int.parse(target[2]!) ~/ 2 - 1;
        if (chosen >= block && chosen <= int.parse(lastBlock[1]!) ~/ 2 - 1) {
          block = chosen;
        }
      }
    }
    var start = 0;
    var end = _headings.length;
    while (start < end) {
      final middle = (start + end) ~/ 2;
      final h = _headings[middle];
      if (h.spine < spine || h.spine == spine && h.block <= block) {
        start = middle + 1;
      } else {
        end = middle;
      }
    }
    final index = (start == 0 ? 0 : start - 1) + offset;
    return index >= 0 && index < items.length ? items[index] : null;
  }
}

class _Heading {
  const _Heading(this.spine, this.block, this.label, this.fraction);
  final int spine;
  final int block;
  final String label;
  final double fraction;

  TocItem get item => TocItem(
      id: 'txt-$spine-$block',
      href: 'epubcfi(/6/${2 * (spine + 1)}!/4/${2 * (block + 1)}/1:0)',
      label: label,
      subitems: const [],
      level: 1,
      startPage: 0,
      startPercentage: fraction);
}

List<_Heading>? _readHeadings(
    String path, List<TocItem> original, RegExp pattern) {
  final stream = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeStream(stream);
    String read(String name) {
      final entry = archive.findFile('OEBPS/$name');
      if (entry == null) throw const FormatException('Missing resource');
      final output = OutputMemoryStream();
      entry.writeContent(output);
      return utf8.decode(output.getBytes());
    }

    // Existing TXT imports have no explicit format flag. Check the original
    // converter's empty CSS, OPF layout and sequential spine before trusting
    // the fixed /6 and /4 steps used by the CFI navigation below.
    if (archive.findFile('OEBPS/style.css')?.size != 'body {\n\n}\n'.length ||
        read('style.css') != 'body {\n\n}\n' ||
        archive.findFile('OEBPS/content.opf') == null) {
      return null;
    }
    final opf = XmlDocument.parse(read('content.opf')).rootElement;
    final nodes = opf.childElements.toList();
    if (nodes.length != 3 ||
        nodes[1].name.local != 'manifest' ||
        nodes[2].name.local != 'spine' ||
        nodes[2].getAttribute('toc') != 'ncx') {
      return null;
    }
    final refs = nodes[2].childElements.toList();
    final manifest = {
      for (final item in nodes[1].childElements)
        item.getAttribute('id'): item.getAttribute('href'),
    };
    if (refs.length != original.length ||
        manifest['css'] != 'style.css' ||
        manifest['ncx'] != 'toc.ncx') {
      return null;
    }

    final headings = <_Heading>[];
    for (final (i, ref) in refs.indexed) {
      final name = 'xhtml/$i.xhtml';
      final id = ref.getAttribute('idref');
      if ((id != 'item$i' && id != '$i') ||
          manifest[id] != name ||
          !original[i].href.endsWith(name) ||
          original[i].subitems.isNotEmpty) {
        return null;
      }
      final doc = XmlDocument.parse(read(name)).rootElement;
      final body = doc.childElements.elementAtOrNull(1);
      if (body == null || body.name.local != 'body') return null;
      final lines = <String>[];
      for (final element in body.childElements) {
        if (!const {'p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}
                .contains(element.name.local) ||
            element.childElements.isNotEmpty) {
          return null;
        }
        lines.add(element.innerText.trim());
      }
      final length = lines.fold<int>(0, (n, line) => n + line.length + 1);
      final start = original[i].startPercentage;
      final end = original.elementAtOrNull(i + 1)?.startPercentage ?? 1;
      var cursor = 0;
      for (final (j, line) in lines.indexed) {
        if (line.isNotEmpty && pattern.hasMatch(line)) {
          // Keep the introduction accessible without duplicating a synthetic
          // title which the chunking fallback inserts before the first line.
          if (headings.isEmpty && (i > 0 || j > 1)) {
            headings.add(_Heading(0, 0, original.first.label, 0));
          }
          headings.add(
              _Heading(i, j, line, start + (end - start) * cursor / length));
        }
        cursor += line.length + 1;
      }
    }
    return headings;
  } finally {
    stream.closeSync();
  }
}
