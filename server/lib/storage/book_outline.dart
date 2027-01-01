import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:xml/xml_events.dart';

import '../db/cloud_database.dart';

import 'pdf_tools.dart';

// The same wire key and compatibility check used by useBookOutline on Web.
// A restored book or a second copy with the same title has its own outline.
typedef ReaderOutline = ({String id, List rows});

ReaderOutline? readerOutline(CloudDatabase db, String key, String sha) {
  final raw =
      db.db.select('SELECT state_value FROM web_state WHERE state_key=?', [
    'epub-outline:${jsonEncode([key, sha])}'
  ]).firstOrNull?['state_value'];
  if (raw is! String) return null;
  try {
    final data = jsonDecode(raw);
    if (data is! Map || data['name'] is! String) return null;
    final rows = data['rows'];
    if (rows is! List ||
        rows.isEmpty ||
        !rows.every((r) =>
            r is Map &&
            r['label'] is String &&
            r['href'] is String &&
            r['rank'] is num &&
            r['rank'].isFinite &&
            r['fraction'] is num &&
            r['fraction'].isFinite)) return null;
    return (id: sha256.convert(utf8.encode(raw)).toString(), rows: rows);
  } on FormatException {
    return null;
  }
}

/// Stored in preorder so pagination counts *all* nodes, not just roots.
/// A page that starts mid-branch keeps the parent id and original level.
class OutlineEntry {
  const OutlineEntry(this.title, this.href, this.level, this.fraction,
      {this.page});
  final String title, href;
  final int level;
  final double fraction;
  final int? page;
}

class BookOutline {
  const BookOutline(this.entries,
      {this.pages,
      this.fallback = false,
      this.readerDefined = false,
      this.spineLength,
      this.auxiliary = const {}});
  final int? spineLength;
  final Set<int> auxiliary;
  final List<OutlineEntry> entries;
  final int? pages;
  final bool fallback, readerDefined;

  Map<String, dynamic> page(int offset, int limit) {
    final roots = <Map<String, dynamic>>[];
    final parents = <int, int>{};
    final nodes = <int, Map<String, dynamic>>{};
    final prefix = pages == null ? '' : 'pdf_toc_';
    final starts = <int, int>{};
    for (final item in entries) {
      final page = item.page;
      if (page != null) starts[page] = (starts[page] ?? 0) + 1;
    }
    final ordered = starts.keys.toList()..sort();
    final ends = {
      for (final (i, start) in ordered.indexed)
        start: i + 1 < ordered.length ? ordered[i + 1] - 1 : pages!,
    };
    for (var i = 0; i < entries.length && i < offset + limit; i++) {
      final item = entries[i];
      final parent = parents[item.level - 1];
      parents[item.level] = i;
      if (i < offset) continue;
      final children = <Map<String, dynamic>>[];
      final node = <String, dynamic>{
        'id': '$prefix$i',
        if (parent != null) 'parentId': '$prefix$parent',
        'level': item.level,
        'title': item.title,
        'href': item.href,
        if (item.page case final page?) ...{
          'firstPage': page,
          'lastPage': ends[page],
          if (starts[page]! > 1) 'sharedPage': true,
        },
        'formattedPercentage': '${(item.fraction * 100).toStringAsFixed(2)}%',
        'children': children,
      };
      nodes[i] = node;
      final ancestor = nodes[parent];
      if (ancestor == null) {
        roots.add(node);
      } else {
        (ancestor['children'] as List).add(node);
      }
    }
    return {
      'toc': roots,
      'totalEntries': entries.length,
      if (pages != null) 'totalPages': pages,
      'offset': offset,
      if (offset + nodes.length < entries.length)
        'nextOffset': offset + nodes.length,
      if (readerDefined) 'source': 'reader outline',
      if (fallback) 'source': 'inferred headings',
    };
  }

  Map<String, dynamic>? currentPdf(String cfi) {
    final match = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(cfi);
    final step = int.tryParse(match?[1] ?? '');
    if (step == null || step.isOdd || step < 2 || step ~/ 2 > pages!)
      return null;
    final page = step ~/ 2;
    final span = pdfSpan(page);
    final current = span.starts.firstOrNull;
    final shared = span.starts.length > 1;
    final title = current?.title.trim() ?? '';
    return {
      'href': current?.href ?? cfi,
      'title': shared || title.isEmpty ? 'Page $page' : title,
      if (shared) ...{
        'sharedPage': true,
        'bookmarkTitles': [for (final item in span.starts) item.title],
      },
      if (current == null) 'pageFallback': true,
      'percentage': page / pages!,
    };
  }

  // Poppler resolves physical destination pages but not reliable positions
  // within a page. Distinct bookmarks on the same page share one span.
  ({int first, int last, List<OutlineEntry> starts}) pdfSpan(int page) {
    if (pages == null || page < 1 || page > pages!) {
      throw const FormatException('Invalid PDF page');
    }
    int first = 0, last = pages!;
    for (final entry in entries) {
      final dest = entry.page;
      if (dest == null) continue;
      if (dest <= page && dest > first) first = dest;
      if (dest > page && dest <= last) last = dest - 1;
    }
    if (first == 0) return (first: page, last: page, starts: <OutlineEntry>[]);
    return (
      first: first,
      last: last,
      starts: entries.where((e) => e.page == first).toList()
    );
  }

  static Future<BookOutline> pdf(String path) =>
      PdfTools.outline(path, (pages, xml) async {
        final items = <OutlineEntry>[];
        // Poppler places a sub-outline immediately AFTER the parent item.
        // Consume events incrementally, not a document tree or recursive walk.
        var depth = -1;
        int? page;
        StringBuffer? label;
        void finish() {
          final title = label!.toString();
          final dest = page;
          items.add(OutlineEntry(
            title.replaceAll('\u200b', '').trim().isEmpty ? '' : title,
            dest == null ? '' : 'epubcfi(/6/${dest * 2})',
            depth,
            dest == null ? 0 : (dest - 1) / pages,
            page: dest,
          ));
          label = null;
        }

        await for (final batch in xml.toXmlEvents(validateNesting: true)) {
          for (final event in batch) {
            if (event is XmlStartElementEvent) {
              if (event.name == 'outline' && !event.isSelfClosing) depth++;
              if (event.name != 'item' || depth < 0) continue;
              final attr =
                  event.attributes.where((a) => a.name == 'page').firstOrNull;
              final dest = int.tryParse(attr?.value ?? '');
              page = dest != null && dest > 0 && dest <= pages ? dest : null;
              label = StringBuffer();
              if (event.isSelfClosing) finish();
            } else if (event is XmlEndElementEvent) {
              if (event.name == 'outline') depth--;
              if (event.name == 'item' && label != null) finish();
            } else if (event is XmlTextEvent) {
              label?.write(event.value);
            }
          }
        }
        return BookOutline(items, pages: pages);
      });
}
