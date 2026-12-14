import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'book_passage.dart';

/// Reads only the package and text resources, off the UI isolate.
Future<List<BookPassage>> extractEpub(String path) =>
    Isolate.run(() => _extract(path));

T _withSpine<T>(
    String path,
    T Function(Archive, String, XmlElement, XmlElement, Map<String, XmlElement>)
        read) {
  final input = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final container =
        XmlDocument.parse(_read(archive, 'META-INF/container.xml'));
    final roots =
        container.descendantElements.where((e) => e.name.local == 'rootfile');
    final packages = roots.where(
        (e) => e.getAttribute('media-type') == 'application/oebps-package+xml');
    final opf =
        (packages.firstOrNull ?? roots.firstOrNull)?.getAttribute('full-path');
    if (opf == null) throw const FormatException('Missing EPUB package path');
    final package = XmlDocument.parse(_read(archive, opf)).rootElement;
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

List<BookPassage> _extract(String path) =>
    _withSpine(path, (archive, opf, package, spine, items) {
      final titles = _chapterTitles(archive, opf, items.values);
      final spineStep = _step(package, spine);
      final passages = <BookPassage>[];
      for (final (index, ref) in spine.childElements.indexed) {
        if (ref.name.local != 'itemref') continue;
        final item = items[ref.getAttribute('idref')];
        final href = item?.getAttribute('href');
        if (item == null || href == null || _isNav(item)) continue;
        final type = item.getAttribute('media-type');
        if (type != null && !type.contains('html')) continue;
        final file = _resolve(opf, href);
        if (archive.findFile(file) == null) continue;
        final root = _parseContent(_read(archive, file), type);
        final body = _child(root, 'body');
        if (body == null) continue;
        final title = _child(_child(root, 'head'), 'title')?.innerText.trim();
        final labels = titles[file] ?? const <String, String>{};
        final hasOutline = labels.containsKey('') ||
            labels.isNotEmpty &&
                (labels.containsKey(_anchor(body)) ||
                    body.descendantElements
                        .any((e) => labels.containsKey(_anchor(e))));
        final section = _Section(
          passages,
          '/$spineStep/${(index + 1) * 2}',
          hasOutline ? labels : const {},
          labels[''] ??
              (title != null && title.isNotEmpty
                  ? title
                  : p.posix.basenameWithoutExtension(file)),
        );
        section.visit(body, '/${_step(root, body)}');
        section.flush();
      }
      return passages;
    });

/// The range is half open. TOC hrefs are resolved from the EPUB root by
/// Foliate. Missing anchors must never silently widen a request to a book.
Future<String> epubTextRange(String path, String start, String? end) =>
    Isolate.run(() => _withSpine(path, (archive, opf, package, spine, items) {
          final files = <String, String?>{};
          for (final row in spine.childElements) {
            final item = items[row.getAttribute('idref')];
            final href = item?.getAttribute('href');
            if (item == null || href == null || _isNav(item)) continue;
            final type = item.getAttribute('media-type');
            if (type != null && !type.contains('html')) continue;
            files[_resolve(opf, href)] = type;
          }
          (String, String) resolve(String target) {
            final uri = Uri.parse(target);
            final file = uri.pathSegments.join('/');
            final resolved =
                files.containsKey(file) ? file : _resolve(opf, target);
            if (!files.containsKey(resolved))
              throw const FormatException('Unknown TOC target');
            return (resolved, Uri.decodeComponent(uri.fragment));
          }

          final first = resolve(start);
          final after = end == null ? null : resolve(end);
          final result = StringBuffer();
          var writing = false;
          var finished = false;
          for (final file in files.keys) {
            if (file == after?.$1 && after?.$2 == '') {
              finished = true;
              break;
            }
            if (!writing && file != first.$1) continue;
            final root = _parseContent(_read(archive, file), files[file]);
            final body = _child(root, 'body');
            if (body == null) throw const FormatException('Missing chapter');
            if (first == (file, '')) writing = true;
            void visit(XmlElement element) {
              final anchor = _anchor(element);
              if (anchor != null) {
                if (after == (file, anchor)) {
                  finished = true;
                  return;
                }
                if (first == (file, anchor)) writing = true;
              }
              final name = element.name.local;
              if (_ignored.contains(name) ||
                  element.getAttribute('hidden') != null ||
                  _hidden.hasMatch(element.getAttribute('style') ?? '')) return;
              for (final node in element.children) {
                if (node is XmlElement) {
                  visit(node);
                  if (finished) return;
                } else if (writing && (node is XmlText || node is XmlCDATA)) {
                  result.write(node.value);
                }
              }
              if (writing &&
                  (_blocks.contains(name) || _headings.contains(name)))
                result.writeln();
            }

            visit(body);
            if (finished) break;
            if (!writing || file == after?.$1)
              throw const FormatException('Missing chapter anchor');
            result.writeln();
          }
          if (!writing || (after != null && !finished))
            throw const FormatException('Invalid chapter bounds');
          return result.toString().trim();
        }));

String _read(Archive archive, String name) {
  final entry = archive.findFile(name);
  if (entry == null) throw FormatException('Missing EPUB resource: $name');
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
  for (final item in items) {
    final nav = _isNav(item);
    if (!nav && item.getAttribute('media-type') != 'application/x-dtbncx+xml') {
      continue;
    }
    final href = item.getAttribute('href');
    if (href == null) continue;
    final path = _resolve(opf, href);
    if (archive.findFile(path) == null) continue;
    try {
      final doc = XmlDocument.parse(_read(archive, path),
          entityMapping: const XmlDefaultEntityMapping.html5());
      // The navigation document can also have page lists and landmarks.
      final navs = doc.descendantElements.where((e) => e.name.local == 'nav');
      final toc = navs
          .where((e) => e.attributes.any((attribute) =>
              attribute.name.local == 'type' &&
              attribute.value.split(RegExp(r'\s+')).contains('toc')))
          .firstOrNull;
      final outline = nav ? toc ?? navs.firstOrNull : doc.rootElement;
      if (outline == null) continue;
      for (final node in outline.descendantElements) {
        if (node.name.local != (nav ? 'a' : 'navPoint')) continue;
        final src = nav
            ? node.getAttribute('href')
            : _child(node, 'content')?.getAttribute('src');
        final label = (nav ? node : _child(node, 'navLabel'))?.innerText.trim();
        if (src == null || label == null || label.isEmpty) continue;
        final fragment = Uri.decodeComponent(Uri.parse(src).fragment);
        final labels = titles.putIfAbsent(_resolve(path, src), () => {});
        labels.putIfAbsent(fragment, () => label);
      }
    } on FormatException {
      // A broken optional TOC should not discard readable chapters.
      continue;
    }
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
  _Section(this.passages, this.packagePath, this.labels, this.chapter);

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
        if (!_newParagraph || value.trim().isNotEmpty) {
          if (_newParagraph && _text.isNotEmpty) _text.write('\n');
          _newParagraph = false;
          _runs.add(
              (start: _text.length, path: '$path/${step + 1}', offset: offset));
          // Keep the original UTF-16 length until both endpoints are known.
          _text.write(value.replaceAll('\n', ' '));
        }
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

    var start = 0;
    while (start < raw.length) {
      while (start < raw.length && _space.hasMatch(raw[start])) {
        start++;
      }
      if (start == raw.length) break;
      var end = _split(raw, start);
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
