import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/utils/epub_cfi.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';

enum EpubOutlineSource { original, headings, rule }

/// Only a rule is persisted. Each pane scans its own detached spine documents
/// on reopening, and a damaged/missing rule never replaces the publisher's TOC.
class EpubOutline {
  EpubOutline.original(this.original)
      : source = EpubOutlineSource.original,
        rule = null,
        items = original,
        flat = const [],
        _positions = const [];

  EpubOutline._(this.original, this.source, this.rule, this.items, this.flat,
      this._positions);

  final List<TocItem> original;
  final EpubOutlineSource source;
  final ChapterSplitRule? rule;
  final List<TocItem> items;
  final List<TocItem> flat;
  final List<List<int>> _positions;
  bool get customNavigation => flat.isNotEmpty;

  static String _key(Book book) =>
      'localEpubOutline.${book.id}.${book.md5 ?? book.filePath}';

  static final _changes = StreamController<(String, EpubOutline)>.broadcast();
  static Stream<EpubOutline> changesFor(Book book) =>
      _changes.stream.where((event) => event.$1 == _key(book)).map((e) => e.$2);

  Future<void> apply(Book book) async {
    if (!customNavigation && source != EpubOutlineSource.original) {
      throw StateError('No matching headings');
    }
    final key = _key(book);
    final prefs = Prefs().prefs;
    final ok = source == EpubOutlineSource.original
        ? await prefs.remove(key)
        : await prefs.setString(key, rule?.toJson() ?? 'headings');
    if (!ok) throw StateError('Could not save this chapter rule');
    _changes.add((key, this));
  }

  static Future<EpubOutline> open(
      Book book, List<TocItem> original, EpubWebViewController web) async {
    final native = EpubOutline.original(original);
    final saved = Prefs().prefs.getString(_key(book));
    if (saved == null) return native;
    final rule = saved == 'headings' ? null : ChapterSplitRule.fromJson(saved);
    final outline = await native.preview(
        web,
        rule == null ? EpubOutlineSource.headings : EpubOutlineSource.rule,
        rule);
    return outline.customNavigation ? outline : native;
  }

  Future<EpubOutline> preview(EpubWebViewController web,
      EpubOutlineSource source, ChapterSplitRule? selected) async {
    if (source == EpubOutlineSource.original)
      return EpubOutline.original(original);
    final rule = source == EpubOutlineSource.rule ? selected! : null;
    final response = await web.callAsyncJavaScript(
        functionBody:
            'return window.scanEpubOutline(${rule?.toJson() ?? 'null'});');
    final rows = jsonDecode(response.value as String) as List;
    final roots = <TocItem>[];
    final flat = <TocItem>[];
    final positions = <List<int>>[];
    final parents = <(int, TocItem)>[];
    for (final row in rows) {
      final href = row['href'] as String;
      final position = EpubCfi.bounds(href)?.$1;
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
    return EpubOutline._(original, source, rule, roots, flat, positions);
  }

  TocItem? at(String cfi, {int offset = 0, String? preferredHref}) {
    if (!customNavigation) return null;
    final page = EpubCfi.bounds(cfi);
    if (page == null) return null;
    var where = page.$1;
    final chosen =
        preferredHref == null ? null : EpubCfi.bounds(preferredHref)?.$1;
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
