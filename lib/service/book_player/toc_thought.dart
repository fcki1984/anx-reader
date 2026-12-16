import 'dart:convert';

import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/utils/epub_cfi.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:crypto/crypto.dart';

/// An optional CFI extension separates discussions sharing a physical location,
/// e.g. a volume without a link and the first chapter it opens on. Foliate
/// ignores unknown parameters when navigating, as required by EPUB CFI.
class TocThought {
  TocThought(this.path);

  final List<TocItem> path;

  late final String id = sha256
      .convert(utf8.encode(jsonEncode([
        for (final item in path) [item.href, item.label.trim()]
      ])))
      .toString()
      .substring(0, 24);

  static final _tag = RegExp(r';vnd\.anx\.toc=([a-f0-9]{24})\]\)$');
  static String? idOf(String cfi) => _tag.firstMatch(cfi)?.group(1);

  static String? firstHref(TocItem item) {
    if (item.href.isNotEmpty) return item.href;
    for (final child in item.subitems) {
      final href = firstHref(child);
      if (href != null) return href;
    }
    return null;
  }

  Future<AiReadingQuoteContext?> resolve(
      Book book, EpubWebViewController web) async {
    final href = firstHref(path.last);
    final title = path.last.label.trim();
    if (href == null || title.isEmpty) return null;
    final result = await web.callAsyncJavaScript(
        functionBody:
            'return await window.resolveTocLocation(${jsonEncode(href)});');
    final cfi = result.value;
    if (cfi is! String || EpubCfi.bounds(cfi) == null) return null;
    final prefix = cfi.endsWith('])')
        ? cfi.substring(0, cfi.length - 2)
        : '${cfi.substring(0, cfi.length - 1)}[';
    return AiReadingQuoteContext(
      selectedText: title,
      chapterTitle: path
          .map((item) => item.label.trim())
          .where((t) => t.isNotEmpty)
          .join(' · '),
      bookId: book.id,
      bookTitle: book.title,
      cfi: '$prefix;vnd.anx.toc=$id])',
    );
  }
}
