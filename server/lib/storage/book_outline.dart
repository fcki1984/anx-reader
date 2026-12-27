import 'dart:convert';

import 'package:xml/xml.dart';

import 'pdf_tools.dart';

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
  const BookOutline(this.entries, {this.pages, this.fallback = false});
  final List<OutlineEntry> entries;
  final int? pages;
  final bool fallback;

  Map<String, dynamic> page(int offset, int limit) {
    final roots = <Map<String, dynamic>>[];
    final parents = <int, int>{};
    final nodes = <int, Map<String, dynamic>>{};
    final prefix = pages == null ? '' : 'pdf_toc_';
    // Cap the serialized tree even when every title contains escaped text.
    var remaining = 24000;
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
        'title': _title(item.title),
        'href': item.href,
        'formattedPercentage': '${(item.fraction * 100).toStringAsFixed(2)}%',
        'children': children,
      };
      remaining -= utf8.encode(jsonEncode(node)).length + 1;
      if (remaining < 0) break;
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
      'offset': offset,
      if (offset + nodes.length < entries.length)
        'nextOffset': offset + nodes.length,
      if (fallback) 'source': 'inferred headings',
    };
  }

  Map<String, dynamic>? currentPdf(String cfi) {
    final match = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(cfi);
    final step = int.tryParse(match?[1] ?? '');
    if (step == null || step.isOdd || step < 2 || step ~/ 2 > pages!)
      return null;
    final page = step ~/ 2;
    OutlineEntry? current;
    for (final item in entries) {
      final dest = item.page;
      if (dest != null && dest <= page && dest >= (current?.page ?? 0))
        current = item;
    }
    final title = current?.title.trim() ?? '';
    return {
      'href': current?.href ?? cfi,
      'title': title.isEmpty ? 'Page $page' : _title(title),
      'percentage': page / pages!,
    };
  }

  static Future<BookOutline> pdf(String path) async {
    final (pages, xml) = await PdfTools.outline(path);
    final items = <OutlineEntry>[];
    void visit(XmlElement list, int depth) {
      if (depth > 32) throw const FormatException('PDF outline too deep');
      // Poppler places a sub-outline immediately AFTER the parent item.
      for (final child in list.childElements) {
        if (child.name.local == 'outline') {
          visit(child, depth + 1);
        } else if (child.name.local == 'item') {
          if (items.length >= 10000)
            throw const FormatException('PDF outline too large');
          final dest = int.tryParse(child.getAttribute('page') ?? '');
          final page = dest != null && dest > 0 && dest <= pages ? dest : null;
          // Poppler 26 emits a zero-width space for an empty PDF title.
          // Preserve embedded separators where the title has visible text.
          final title = child.innerText;
          items.add(OutlineEntry(
            title.replaceAll('\u200b', '').trim().isEmpty ? '' : _title(title),
            page == null ? '' : 'epubcfi(/6/${page * 2})',
            depth,
            page == null ? 0 : (page - 1) / pages,
            page: page,
          ));
        }
      }
    }

    if (xml != null) visit(XmlDocument.parse(xml).rootElement, 0);
    return BookOutline(items, pages: pages);
  }
}

String _title(String text) {
  if (text.length <= 180) return text;
  return text.substring(0, text.codeUnitAt(180) & 0xfc00 == 0xdc00 ? 179 : 180);
}
