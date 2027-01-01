import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'book_passage.dart';

// Navigation and targeted reads materialize one resource at a time. Use
// the existing outline decode budget for that DOM, not the sum of files
// already released. The separate full-index budget is checked in _extract.
const _resourceLimit = 128 << 20;

/// Reads only the package and text resources, off the UI isolate.
Future<List<BookPassage>> extractEpub(String path,
        {String? onlyLocator,
        int? spineIndex,
        int? lastSpineIndex,
        Set<String> chapterBreaks = const {},
        bool bounded = false,
        bool splitPassages = true}) =>
    Isolate.run(() => _extract(path, onlyLocator,
        spineIndex: spineIndex,
        lastSpineIndex: lastSpineIndex,
        chapterBreaks: chapterBreaks,
        bounded: bounded,
        splitPassages: splitPassages));

/// Navigation order and hierarchy are independent of chapter text. Map each
/// local target to the same DOM steps as [extractEpub], including duplicate
/// links. A group or unresolved target has no readable locator.
typedef EpubOutlineItem = ({
  String title,
  int level,
  String href,
  double fraction
});
typedef _NavItem = ({String title, int level, String file, String fragment});

Future<
    ({
      List<EpubOutlineItem> items,
      bool fallback,
      int spineLength,
      Set<int> auxiliary
    })> extractEpubOutline(String path,
        {bool spineOnly = false}) =>
    Isolate.run(() => _withSpine(path, (archive, opf, package, spine, items) {
          final auxiliary = <int>{};
          // A reader-defined outline already supplies its boundaries. Avoid
          // walking every heading or an unrelated, broken navigation file.
          if (spineOnly) {
            for (final (index, ref) in spine.childElements.indexed) {
              if (ref.getAttribute('linear') == 'no') auxiliary.add(index);
            }
            return (
              fallback: false,
              spineLength: spine.childElements.length,
              auxiliary: auxiliary,
              items: <EpubOutlineItem>[]
            );
          }
          final rows = _navigation(archive, opf, items.values);
          final fallback = rows.isEmpty;
          final targets = <String, Set<String>>{};
          for (final row in rows) {
            if (row.file.isNotEmpty)
              (targets[row.file] ??= {}).add(row.fragment);
          }
          final headings = <String, ({String title, int offset})>{};
          final positions = <(String, String), String>{};
          final offsets = <String, int>{};
          final step = _step(package, spine);
          var total = 0;
          for (final (index, ref) in spine.childElements.indexed) {
            if (ref.name.local != 'itemref') continue;
            if (ref.getAttribute('linear') == 'no') auxiliary.add(index);
            final item = items[ref.getAttribute('idref')];
            final src = item?.getAttribute('href');
            if (item == null || src == null) continue;
            final file = _resolve(opf, src);
            final entry = archive.findFile(file);
            if (entry == null) continue;
            final first = !offsets.containsKey(file);
            offsets.putIfAbsent(file, () => total);
            if (ref.getAttribute('linear') != 'no') total += entry.size;
            final wanted = targets[file];
            final type = item.getAttribute('media-type');
            if (!first ||
                !fallback && wanted == null ||
                _isNav(item) ||
                type != null && !type.contains('html')) continue;
            final root = _parseContent(
                _read(archive, file, limit: _resourceLimit), type);
            final body = _child(root, 'body');
            if (body == null) continue;
            final packagePath = '/$step/${(index + 1) * 2}';
            final bodyPath = '/${_step(root, body)}';
            if (wanted == null) {
              // No declared outline. Reuse the normal heading boundaries, but
              // only retain labels for sections with text, never their passages.
              final title =
                  _child(_child(root, 'head'), 'title')?.innerText.trim();
              late final _Section section;
              section = _Section(
                  [],
                  packagePath,
                  const {},
                  title?.isNotEmpty == true
                      ? title!
                      : p.posix.basenameWithoutExtension(file),
                  find: (raw, _, __) {
                if (raw.trim().isEmpty) return;
                headings[section.chapterId] =
                    (title: section.chapter, offset: offsets[file]!);
              });
              section.visit(body, bodyPath);
              section.flush();
              continue;
            }
            final prefix = 'epubcfi($packagePath!';
            if (wanted.remove('')) positions[(file, '')] = '$prefix$bodyPath)';
            // Keep only the ancestors, including for a wide, flat chapter.
            Iterable<(XmlElement, String)> children(
                    XmlElement element, String path) =>
                element.childElements.indexed
                    .map((e) => (e.$2, '$path/${(e.$1 + 1) * 2}'));
            final stack = [
              [(body, bodyPath)].iterator
            ];
            while (wanted.isNotEmpty && stack.isNotEmpty) {
              if (!stack.last.moveNext()) {
                stack.removeLast();
                continue;
              }
              final (element, path) = stack.last.current;
              final id = _anchor(element);
              if (id != null && wanted.remove(id))
                positions[(file, id)] = '$prefix$path)';
              stack.add(children(element, path).iterator);
            }
          }
          return (
            fallback: fallback,
            spineLength: spine.childElements.length,
            auxiliary: auxiliary,
            items: [
              for (final h in headings.entries)
                (
                  title: h.value.title,
                  level: 1,
                  href: h.key,
                  fraction: total == 0 ? 0.0 : h.value.offset / total
                ),
              for (final row in rows)
                (
                  title: row.title,
                  level: row.level,
                  href: positions[(row.file, row.fragment)] ?? '',
                  fraction: total == 0 ? 0.0 : (offsets[row.file] ?? 0) / total
                ),
            ]
          );
        }, metadataLimit: _resourceLimit));

List<_NavItem> _navigation(
    Archive archive, String opf, Iterable<XmlElement> items) {
  // EPUB3 nav has priority over the EPUB2 compatibility NCX regardless of
  // manifest order. Never mix page lists or landmarks into the chapter tree.
  final resources = [
    ...items.where(_isNav),
    ...items.where(
        (e) => e.getAttribute('media-type') == 'application/x-dtbncx+xml'),
  ];
  for (final item in resources) {
    final src = item.getAttribute('href');
    if (src == null) continue;
    final path = _resolve(opf, src);
    if (archive.findFile(path) == null) continue;
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(_read(archive, path, limit: _resourceLimit),
          entityMapping: const XmlDefaultEntityMapping.html5());
    } on XmlException {
      continue;
    }
    final nav = _isNav(item);
    XmlElement? list;
    if (nav) {
      final navs = doc.descendantElements.where((e) => e.name.local == 'nav');
      final toc = navs
          .where((e) => e.attributes.any((a) =>
              a.name.local == 'type' &&
              a.value.split(RegExp(r'\s+')).contains('toc')))
          .firstOrNull;
      final root = toc ??
          navs
              .where((e) => !e.attributes.any((a) => a.name.local == 'type'))
              .firstOrNull;
      list = _child(root, 'ol') ?? root;
    } else {
      list = _child(doc.rootElement, 'navMap');
    }
    if (list == null) continue;
    final rows = <_NavItem>[];
    final stack = [list.childElements.iterator];
    while (stack.isNotEmpty) {
      if (!stack.last.moveNext()) {
        stack.removeLast();
        continue;
      }
      final node = stack.last.current;
      final level = stack.length;
      if (nav
          ? !{'li', 'a', 'span'}.contains(node.name.local)
          : node.name.local != 'navPoint') continue;
      final link = !nav
          ? _child(node, 'navLabel')
          : node.name.local == 'li'
              ? _child(node, 'a') ?? _child(node, 'span')
              : node;
      final label =
          link?.innerText.trim().replaceAll(RegExp(r'\s+'), ' ') ?? '';
      final title =
          label.isEmpty ? link?.getAttribute('title')?.trim() ?? '' : label;
      final raw = (nav
              ? link?.getAttribute('href')
              : _child(node, 'content')?.getAttribute('src'))
          ?.trim();
      var file = '', fragment = '';
      if (raw != null && raw.isNotEmpty) {
        try {
          final uri = Uri.parse(raw);
          if (!uri.hasScheme && !uri.hasAuthority) {
            fragment = Uri.decodeComponent(uri.fragment);
            file = _resolve(path, raw);
          }
        } on FormatException {
          // Keep the label and children even for a broken link.
        }
      }
      rows.add((title: title, level: level, file: file, fragment: fragment));
      final nested = nav ? _child(node, 'ol') : node;
      if (nested != null) stack.add(nested.childElements.iterator);
    }
    if (rows.isNotEmpty) return rows;
  }
  return [];
}

/// Resolve the same occurrence in the original EPUB and the indexed spine
/// item. A mismatched count (hidden text, an incomplete index, etc.) is not
/// sufficient evidence to jump to a similarly worded paragraph.
Future<String?> locateEpubQuote(
  String path, {
  required int spineIndex,
  required String href,
  required String text,
  required int occurrence,
  required int totalOccurrences,
}) =>
    Isolate.run(() {
      if (text.trim().isEmpty ||
          occurrence < 0 ||
          occurrence >= totalOccurrences) return null;
      final pattern = RegExp(
          text.trim().split(RegExp(r'\s+')).map(RegExp.escape).join(r'\s+'),
          caseSensitive: false);
      String? locator;
      var count = 0;
      _extract(path, null, spineIndex: spineIndex, expectedHref: href,
          find: (raw, endpoint, packagePath) {
        for (final match in pattern.allMatches(raw)) {
          if (count++ == occurrence) {
            locator = _range(packagePath, endpoint(match.start),
                endpoint(match.end - 1, end: true));
          }
        }
      });
      return count == totalOccurrences ? locator : null;
    });

typedef _MatchSection = void Function(String raw,
    String Function(int index, {bool end}) endpoint, String packagePath);

/// Verify that the package points to a readable chapter before replacing
/// the original file. Image-only books are valid even without indexed text.
Future<void> validateEpub(String path) => Isolate.run(() {
      _withSpine(path, (archive, opf, package, spine, items) {
        for (final ref in spine.childElements) {
          if (ref.name.local != 'itemref') continue;
          final item = items[ref.getAttribute('idref')];
          final href = item?.getAttribute('href');
          if (href == null) continue;
          final file = _resolve(opf, href);
          if (archive.findFile(file) == null) continue;
          final chapter = _read(archive, file);
          if (chapter.trim().isNotEmpty) return;
        }
        throw const FormatException('Missing EPUB content');
      });
    });

T _withSpine<T>(
    String path,
    T Function(Archive, String, XmlElement, XmlElement, Map<String, XmlElement>)
        read,
    {int? metadataLimit}) {
  final input = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final container = XmlDocument.parse(
        _read(archive, 'META-INF/container.xml', limit: metadataLimit));
    final roots =
        container.descendantElements.where((e) => e.name.local == 'rootfile');
    final packages = roots.where(
        (e) => e.getAttribute('media-type') == 'application/oebps-package+xml');
    final opf =
        (packages.firstOrNull ?? roots.firstOrNull)?.getAttribute('full-path');
    if (opf == null) throw const FormatException('Missing EPUB package path');
    final package = XmlDocument.parse(_read(archive, opf, limit: metadataLimit))
        .rootElement;
    final manifest = _child(package, 'manifest');
    final spine = _child(package, 'spine');
    if (manifest == null || spine == null) {
      throw const FormatException('Missing EPUB manifest or spine');
    }

    final items = {
      for (final item in manifest.childElements)
        if (item.name.local == 'item' && item.getAttribute('id') != null)
          item.getAttribute('id')!: item,
    };
    return read(archive, opf, package, spine, items);
  } finally {
    input.closeSync();
  }
}

List<BookPassage> _extract(String path, String? onlyLocator,
        {int? spineIndex,
        int? lastSpineIndex,
        Set<String> chapterBreaks = const {},
        String? expectedHref,
        _MatchSection? find,
        bool splitPassages = true,
        bool bounded = false}) =>
    _withSpine(path, (archive, opf, package, spine, items) {
      // Even quote lookup needs these boundaries. Joining text across
      // adjacent chapter anchors can change a phrase's occurrence number.
      final titles = _chapterTitles(archive, opf, items.values);
      // Reader-defined headings may start inside a paragraph and do not have
      // to be present in the publisher's navigation document.
      final pending = {for (final cfi in chapterBreaks) cfi: false};
      final spineStep = _step(package, spine);
      final passages = <BookPassage>[];
      var decoded = 0, characters = 0;
      for (final (index, ref) in spine.childElements.indexed) {
        if (ref.name.local != 'itemref') continue;
        if (spineIndex != null) {
          if (index < spineIndex || index > (lastSpineIndex ?? spineIndex))
            continue;
          if (index != spineIndex && ref.getAttribute('linear') == 'no')
            continue;
        }
        if (onlyLocator != null &&
            !onlyLocator.startsWith('epubcfi(/$spineStep/${(index + 1) * 2}!'))
          continue;
        final item = items[ref.getAttribute('idref')];
        final href = item?.getAttribute('href');
        if (item == null || href == null || href.isEmpty) {
          if (bounded || lastSpineIndex != null)
            throw const FormatException('Incomplete EPUB section');
          continue;
        }
        if (_isNav(item)) continue;
        final type = item.getAttribute('media-type');
        if (type != null && !type.contains('html')) continue;
        final file = _resolve(opf, href);
        if (expectedHref != null && expectedHref != file) continue;
        final entry = archive.findFile(file);
        if (entry == null) {
          if (bounded || lastSpineIndex != null)
            throw const FormatException('Incomplete EPUB section');
          continue;
        }
        if (bounded && (decoded += entry.size) > 256 << 20) {
          throw const FormatException('EPUB sections too large');
        }
        final root = _parseContent(
            _read(archive, file,
                limit: spineIndex == null && !bounded ? null : _resourceLimit),
            type);
        final body = _child(root, 'body');
        if (body == null) {
          if (bounded || lastSpineIndex != null)
            throw const FormatException('Incomplete EPUB section');
          continue;
        }
        final title = _child(_child(root, 'head'), 'title')?.innerText.trim();
        final labels = titles[file] ?? const <String, String>{};
        final hasOutline = labels.containsKey('') ||
            labels.isNotEmpty &&
                (labels.containsKey(_anchor(body)) ||
                    body.descendantElements
                        .any((e) => labels.containsKey(_anchor(e))));
        final previous = passages.length;
        final section = _Section(
          passages,
          '/$spineStep/${(index + 1) * 2}',
          hasOutline ? labels : const {},
          labels[''] ??
              (title != null && title.isNotEmpty
                  ? title
                  : p.posix.basenameWithoutExtension(file)),
          find: find,
          breaks: pending,
          splitPassages: splitPassages,
        );
        section.visit(body, '/${_step(root, body)}');
        section.flush();
        if (bounded) {
          for (var i = previous; i < passages.length; i++) {
            characters += passages[i].text.length;
            if (characters > 32000000 || i >= 100000) {
              throw const FormatException('EPUB text too large');
            }
          }
        }
      }
      if (pending.containsValue(false)) {
        throw const FormatException('Unresolved EPUB chapter boundary');
      }
      return onlyLocator == null
          ? passages
          : passages.where((p) => p.locator == onlyLocator).toList();
    }, metadataLimit: spineIndex == null && !bounded ? null : _resourceLimit);

String _read(Archive archive, String name, {int? limit}) {
  final entry = archive.findFile(name);
  if (entry == null) throw FormatException('Missing EPUB resource: $name');
  if (limit != null && entry.size > limit)
    throw const FormatException('EPUB entry too large');
  final output = OutputMemoryStream();
  entry.writeContent(output);
  return utf8
      .decode(output.getBytes(), allowMalformed: true)
      .replaceAll(RegExp(r'\r\n?'), '\n');
}

String _resolve(String base, String href) =>
    Uri(path: base).resolve(href).pathSegments.join('/');

XmlElement? _child(XmlElement? parent, String name) =>
    parent?.childElements.where((e) => e.name.local == name).firstOrNull;

int _step(XmlElement parent, XmlElement child) =>
    (parent.childElements.takeWhile((e) => e != child).length + 1) * 2;

bool _isNav(XmlElement item) =>
    item.getAttribute('properties')?.split(RegExp(r'\s+')).contains('nav') ??
    false;

Map<String, Map<String, String>> _chapterTitles(
  Archive archive,
  String opf,
  Iterable<XmlElement> items,
) {
  final titles = <String, Map<String, String>>{};
  try {
    for (final row in _navigation(archive, opf, items)) {
      if (row.file.isEmpty) continue;
      final labels = titles[row.file] ??= {};
      if (labels[row.fragment]?.isNotEmpty != true)
        labels[row.fragment] = row.title;
    }
  } on FormatException {
    // A broken optional TOC should not discard readable chapters.
  }
  return titles;
}

XmlElement _parseContent(String source, String? type) {
  // Match foliate's XML parser and its HTML fallback, including implied
  // elements (head, tbody, etc.) that change CFI step numbers.
  if (type != 'text/html') {
    try {
      final root = XmlDocument.parse(source,
              entityMapping: const XmlDefaultEntityMapping.html5())
          .rootElement;
      if (root.name.namespaceUri != null) return root;
    } on XmlException {
      // Fall through for malformed XHTML.
    }
  }
  return _fromHtml(html.parse(source).documentElement!);
}

XmlElement _fromHtml(dom.Element element) => XmlElement(
      XmlName(element.localName!),
      [
        for (final key in const ['hidden', 'style', 'id', 'name'])
          if (element.attributes[key] case final value?)
            XmlAttribute(XmlName(key), value),
      ],
      [
        for (final n in element.nodes)
          if (n is dom.Text)
            XmlText(n.data)
          else if (n is dom.Element)
            _fromHtml(n),
      ],
    );

String? _anchor(XmlElement element) =>
    element.getAttribute('id') ??
    element.getAttribute('xml:id') ??
    (element.name.local == 'a' ? element.getAttribute('name') : null);

const _blocks = {
  'address',
  'article',
  'aside',
  'blockquote',
  'br',
  'dd',
  'div',
  'dt',
  'figcaption',
  'figure',
  'footer',
  'header',
  'hr',
  'li',
  'main',
  'p',
  'pre',
  'section',
  'td',
  'th',
  'tr',
};
const _headings = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};
const _ignored = {'script', 'style', 'template', 'noscript', 'nav'};
final _hidden = RegExp(r'(display\s*:\s*none|visibility\s*:\s*hidden)',
    caseSensitive: false);
final _space = RegExp(r'\s');
final _sentence = RegExp(r'[。！？.!?]');

class _Section {
  _Section(this.passages, this.packagePath, this.labels, this.chapter,
      {this.find, this.breaks = const {}, this.splitPassages = true});
  final Map<String, bool> breaks;
  final _MatchSection? find;
  final bool splitPassages;

  final List<BookPassage> passages;
  final String packagePath;
  final Map<String, String> labels;
  String chapter;
  late String chapterId;
  final _text = StringBuffer();
  final _runs = <({int start, String path, int offset})>[];
  bool _newParagraph = false;

  void visit(XmlElement element, String path) {
    final name = element.name.local;
    final label = labels[_anchor(element)];
    if (name == 'body' || label != null) {
      flush();
      chapterId = 'epubcfi($packagePath!$path)';
      if (label != null) chapter = label;
    }
    if (_ignored.contains(name) ||
        element.getAttribute('hidden') != null ||
        _hidden.hasMatch(element.getAttribute('style') ?? '')) {
      return;
    }
    if (breaks.isNotEmpty) {
      final id = 'epubcfi($packagePath!$path)';
      if (breaks[id] == false) {
        flush();
        breaks[id] = true;
        chapterId = id;
      }
    }
    final heading = _headings.contains(name);
    if (heading && element.innerText.trim().isNotEmpty) {
      // Keep chunk boundaries at subheadings, but only use headings as
      // chapter boundaries when the document has no usable TOC.
      flush();
      if (labels.isEmpty) {
        chapterId = 'epubcfi($packagePath!$path)';
        chapter = element.innerText.trim();
      }
    }
    final block = heading || _blocks.contains(name);
    if (block) _newParagraph = true;

    // As in foliate's epubcfi.js, even steps count element siblings. Adjacent
    // text and CDATA nodes share one odd step, even across XML comments.
    var step = 0;
    var offset = 0;
    for (final child in element.children) {
      if (child is XmlElement) {
        step += 2;
        offset = 0;
        visit(child, '$path/$step');
      } else if (child is XmlText || child is XmlCDATA) {
        final value = child.value!;
        final textPath = '$path/${step + 1}';
        var start = 0;
        void append(int end) {
          if (end <= start) return;
          final piece = value.substring(start, end);
          if (!_newParagraph || piece.trim().isNotEmpty) {
            if (_newParagraph && _text.isNotEmpty) _text.write('\n');
            _newParagraph = false;
            _runs.add(
                (start: _text.length, path: textPath, offset: offset + start));
            // Keep the original UTF-16 length until both endpoints are known.
            _text.write(piece.replaceAll('\n', ' '));
          }
          start = end;
        }

        if (breaks.isNotEmpty) {
          final prefix = 'epubcfi($packagePath!$textPath:';
          for (final id in breaks.keys) {
            if (breaks[id]! || !id.startsWith(prefix)) continue;
            final cut =
                int.parse(id.substring(prefix.length, id.length - 1)) - offset;
            if (cut < start || cut > value.length) continue;
            if (cut < value.length &&
                cut > 0 &&
                value.codeUnitAt(cut) & 0xfc00 == 0xdc00) {
              throw const FormatException('Invalid EPUB chapter boundary');
            }
            append(cut);
            flush();
            breaks[id] = true;
            chapterId = id;
          }
        }
        append(value.length);
        offset += value.length;
      }
    }
    if (block) _newParagraph = true;
  }

  void flush() {
    final raw = _text.toString();
    var run = 0;
    String endpoint(int index, {bool end = false}) {
      while (run + 1 < _runs.length && _runs[run + 1].start <= index) {
        run++;
      }
      final r = _runs[run];
      return '${r.path}:${r.offset + index - r.start + (end ? 1 : 0)}';
    }

    if (find != null) {
      find!(raw, endpoint, packagePath);
      _text.clear();
      _runs.clear();
      return;
    }
    var start = 0;
    while (start < raw.length) {
      while (start < raw.length && _space.hasMatch(raw[start])) {
        start++;
      }
      if (start == raw.length) break;
      // Reading a section must not introduce a newline at each search chunk.
      var end = splitPassages ? _split(raw, start) : raw.length;
      while (end > start && _space.hasMatch(raw[end - 1])) {
        end--;
      }
      final from = endpoint(start);
      final to = endpoint(end - 1, end: true);
      passages.add(BookPassage(
        text: raw.substring(start, end).replaceAll(RegExp(r'[^\S\n]+'), ' '),
        chapter: chapter,
        chapterId: chapterId,
        locator: _range(packagePath, from, to),
      ));
      start = end;
    }
    _text.clear();
    _runs.clear();
  }
}

int _split(String raw, int start) {
  const maxLength = 600;
  final end = math.min(start + maxLength, raw.length);
  if (end == raw.length) return end;
  final window = raw.substring(start + 300, end);
  for (final boundary in ['\n', _sentence, _space]) {
    final last = window.lastIndexOf(boundary);
    if (last >= 0) return start + 300 + last + 1;
  }
  // JS and Dart both use UTF-16. Never split a surrogate pair.
  return raw.codeUnitAt(end) & 0xfc00 == 0xdc00 ? end - 1 : end;
}

String _range(String packagePath, String from, String to) {
  final a = from.split('/');
  final b = to.split('/');
  var common = 1;
  while (a[common] == b[common]) {
    common++;
  }
  final parent = a.take(common).join('/');
  return 'epubcfi($packagePath!$parent,/${a.skip(common).join('/')},/${b.skip(common).join('/')})';
}
