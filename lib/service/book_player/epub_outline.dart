import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/utils/epub_cfi.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';

enum EpubOutlineSource { original, supplement, headings, rule }

/// Keep the applied rule snapshot separate from the shared rule library.
/// The local scan cache is disposable and never part of a preferences backup.
class EpubOutline {
  EpubOutline.original(this.original)
      : source = EpubOutlineSource.original,
        rule = null,
        items = original,
        flat = const [],
        _positions = const [],
        _rows = null;

  EpubOutline._(this.original, this.source, this.rule, this.items, this.flat,
      this._positions, this._rows);

  final List<TocItem> original;
  final EpubOutlineSource source;
  final ChapterSplitRule? rule;
  final List<TocItem> items;
  final List<TocItem> flat;
  final List<List<int>> _positions;
  final String? _rows;
  bool get customNavigation => flat.isNotEmpty;

  // Key by node identity. Different volumes can repeat both an id and a title.
  late final Map<TocItem, String> _parents = _parentPaths();
  String parentPath(TocItem item) => _parents[item] ?? '';
  String previewLabel(TocItem item) => [
        if (parentPath(item).isNotEmpty) parentPath(item),
        item.label
      ].join(' › ');

  Map<TocItem, String> _parentPaths() {
    final paths = <TocItem, String>{};
    void visit(List<TocItem> entries, String parent) {
      for (final item in entries) {
        paths[item] = parent;
        if (item.subitems.isNotEmpty) {
          visit(item.subitems,
              parent.isEmpty ? item.label : '$parent › ${item.label}');
        }
      }
    }

    visit(items, '');
    return paths;
  }

  static String _key(Book book) =>
      'localEpubOutline.${book.id}.${book.md5 ?? book.filePath}';

  /// A saved book retains its applied copy even after another device edits
  /// or deletes the shared rule. Only report known local associations.
  static List<({String title, String rule})> outdatedRules(
      Iterable<Book> books) {
    final prefs = Prefs();
    final known = {
      for (final rule in prefs.chapterSplitCustomRules) rule.id: rule
    };
    final result = <({String title, String rule})>[];
    for (final book in books) {
      if (book.isDeleted) continue;
      final data = prefs.prefs.get(_key(book));
      if (data is! String || !data.startsWith('{')) continue;
      try {
        final saved = ChapterSplitRule.fromJson(data);
        if (saved.isBuiltin) continue;
        final now = known[saved.id];
        if (now == null ||
            now.pattern != saved.pattern ||
            now.caseSensitive != saved.caseSensitive ||
            now.multiLine != saved.multiLine) {
          result.add((title: book.title, rule: saved.name));
        }
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return result;
  }

  static final _changes = StreamController<(String, EpubOutline)>.broadcast();
  static Stream<EpubOutline> changesFor(Book book) =>
      _changes.stream.where((event) => event.$1 == _key(book)).map((e) => e.$2);

  String get _selection => rule?.toJson() ?? source.name;

  // Only reuse positions for a known book revision. Legacy books without a
  // fingerprint are scanned on demand rather than trusting a mutable path.
  static Future<File?> _cache(Book book, String selection) async {
    if (book.md5?.isNotEmpty != true) return null;
    final hash =
        sha256.convert(utf8.encode(jsonEncode([1, _key(book), selection])));
    return File(
        p.join((await getAnxCacheDir()).path, 'epub_outlines', '$hash.json'));
  }

  Future<void> _cacheScan(Book book) async {
    if (_rows == null || !customNavigation) return;
    try {
      final file = await _cache(book, _selection);
      if (file == null) return;
      await file.parent.create(recursive: true);
      await file.writeAsString(_rows);
    } catch (_) {
      // Storage pressure must not prevent applying a valid rule.
    }
  }

  Future<void> apply(Book book) async {
    if (!customNavigation && source != EpubOutlineSource.original) {
      throw StateError('No matching headings');
    }
    final key = _key(book);
    final prefs = Prefs().prefs;
    final ok = source == EpubOutlineSource.original
        ? await prefs.remove(key)
        : await prefs.setString(key, _selection);
    if (!ok) throw StateError('Could not save this chapter rule');
    _changes.add((key, this));
    await _cacheScan(book);
  }

  static Future<EpubOutline> open(
      Book book, List<TocItem> original, EpubWebViewController web) async {
    final native = EpubOutline.original(original);
    final saved = Prefs().prefs.getString(_key(book));
    if (saved == null) return native;
    try {
      final source = switch (saved) {
        'headings' => EpubOutlineSource.headings,
        'supplement' => EpubOutlineSource.supplement,
        _ => EpubOutlineSource.rule,
      };
      final rule = source == EpubOutlineSource.rule
          ? ChapterSplitRule.fromJson(saved)
          : null;
      try {
        final file = await _cache(book, saved);
        if (file != null && await file.exists()) {
          final cached = native._build(source, rule, await file.readAsString());
          if (cached.customNavigation) return cached;
        }
      } catch (_) {
        // A missing or corrupt cache is recoverable from the original EPUB.
      }
      final outline = await native.preview(web, source, rule);
      await outline._cacheScan(book);
      return outline.customNavigation ? outline : native;
    } on FormatException {
      return native;
    } on TypeError {
      // A damaged or incompatible rule snapshot must not hide the native TOC.
      return native;
    }
  }

  Future<EpubOutline> preview(EpubWebViewController web,
      EpubOutlineSource source, ChapterSplitRule? selected) async {
    if (source == EpubOutlineSource.original) {
      return EpubOutline.original(original);
    }
    final rule = source == EpubOutlineSource.rule ? selected! : null;
    final options = source == EpubOutlineSource.supplement
        ? const {'supplement': true}
        : rule?.toMap();
    final response = await web.callAsyncJavaScript(
        functionBody: 'return window.scanEpubOutline(${jsonEncode(options)});');
    return _build(source, rule, response.value as String);
  }

  EpubOutline _build(
      EpubOutlineSource source, ChapterSplitRule? rule, String encoded) {
    final rows = jsonDecode(encoded) as List;
    final roots = <TocItem>[];
    final flat = <TocItem>[];
    final positions = <List<int>>[];
    final parents = <(int, TocItem)>[];
    for (final row in rows) {
      final href = row['href'] as String;
      final position = EpubCfi.bounds(row['position'] as String? ?? href)?.$1;
      if (position != null &&
          positions.isNotEmpty &&
          EpubCfi.compare(positions.last, position) > 0) {
        throw const FormatException('Unordered chapter locations');
      }
      if (position == null) throw const FormatException('Unsupported CFI');
      final rank = row['rank'] as int;
      while (parents.isNotEmpty && parents.last.$1 >= rank) {
        parents.removeLast();
      }
      final entry = TocItem(
        id: 'epub-${flat.length}',
        href: href,
        label: row['label'] as String,
        level: parents.length + 1,
        startPercentage: (row['fraction'] as num).toDouble(),
        startPage: 0,
        subitems: [],
      );
      (parents.isEmpty ? roots : parents.last.$2.subitems).add(entry);
      parents.add((rank, entry));
      flat.add(entry);
      positions.add(position);
    }
    return EpubOutline._(
        original, source, rule, roots, flat, positions, encoded);
  }

  List<int>? _publisherPosition(String href) {
    final index = flat.indexWhere((item) => item.href == href);
    return index < 0 ? null : _positions[index];
  }

  TocItem? at(String cfi, {int offset = 0, String? preferredHref}) {
    if (!customNavigation) return null;
    final page = EpubCfi.bounds(cfi);
    if (page == null) return null;
    var where = page.$1;
    final chosen = preferredHref == null
        ? null
        : EpubCfi.bounds(preferredHref)?.$1 ??
            _publisherPosition(preferredHref);
    if (chosen != null &&
        EpubCfi.compare(chosen, where) >= 0 &&
        EpubCfi.compare(chosen, page.$2) <= 0) {
      where = chosen;
    }
    var start = 0;
    var end = flat.length;
    while (start < end) {
      final middle = (start + end) ~/ 2;
      if (EpubCfi.compare(_positions[middle], where) <= 0) {
        start = middle + 1;
      } else {
        end = middle;
      }
    }
    final index = start - 1 + offset;
    return index >= 0 && index < flat.length ? flat[index] : null;
  }
}
