import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/search/search_report.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'tool_tile_base.dart';

class SearchStepTile extends StatelessWidget {
  const SearchStepTile({super.key, required this.step});

  final ParsedToolStep step;

  bool get web => step.name == TavilySearchTool.id;

  Map? _data() {
    final output = step.output;
    if (output == null) return null;
    try {
      if (jsonDecode(output) case {'data': Map data}
          when data['results'] is List) {
        if (web) return data['source'] == 'web' ? data : null;
        // Older book receipts have a book ID and no explicit source kind.
        if (data['bookId'] is int &&
            (data['source'] == null || data['source'] == 'book')) {
          return data;
        }
      }
    } on FormatException {
      // A damaged history entry must not expose raw output or unverified links.
    }
    return null;
  }

  Future<void> _open(BuildContext context, Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // The OS may have no browser available.
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).commonFailed)),
    );
  }

  Iterable<Widget> _rows(BuildContext context, List results) sync* {
    for (final item in results.whereType<Map>()) {
      if (web) {
        final uri = webUri(item['url']);
        if (uri == null) continue;
        final title = item['title'];
        yield ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(title is String ? title : uri.host,
              maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle:
              Text(uri.host, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.open_in_new, size: 18),
          onTap: () => _open(context, uri),
        );
      } else if (item
          case {
            'source': int id,
            'chapterTitle': String chapter,
            'matches': [{'match': String text}],
          } when id > 0 && text.trim().isNotEmpty) {
        yield Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: SelectableText('[$id] $chapter\n$text'),
        );
      }
    }
  }

  String _failure(L10n l) => switch (SearchIssue.fromCode(step.error)) {
        SearchIssue.permission => l.searchPermissionLost,
        SearchIssue.model => l.searchAgentLost,
        SearchIssue.book => l.searchBookScope,
        SearchIssue.source => l.searchSourceLost,
        SearchIssue.timeout => l.searchTimedOut,
        SearchIssue.failed => l.searchDelegateFailed,
      };

  String _mode(L10n l, Object? mode) => switch (mode) {
        'hybrid' => l.lookupPathHybrid,
        'keyword' => l.lookupPathKeyword,
        'lexical' => l.lookupPathLexical,
        'semantic' => l.bookSemantic,
        _ => '',
      };

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final data = _data();
    final pending = step.status == 'pending';
    final rows = !pending && step.status == 'success' && data != null
        ? _rows(context, data['results']).toList()
        : <Widget>[];
    final failed = !pending &&
        (step.status == 'failed' ||
            data == null ||
            (rows.isEmpty && (data['results'] as List).isNotEmpty));
    final title = web ? l.tavilySources : l.searchBookEvidence;
    final modes = data?['modes'];
    final details = <String>[
      if (failed)
        _failure(l)
      else if (!pending) ...[
        if (!web && data?['bookTitle'] is String) data!['bookTitle'],
        if (data?['rounds'] case final int rounds)
          l.searchRoundCount(rows.length, rounds),
        if (!web && modes is List)
          modes.map((m) => _mode(l, m)).where((s) => s.isNotEmpty).join(' → '),
        if (rows.isEmpty)
          data?['outcome'] == 'filtered'
              ? l.searchFiltered
              : web
                  ? l.tavilyEmpty
                  : l.searchBookEmpty,
        if (data?['reusedClues'] == true) l.searchCluesReused,
      ],
    ]..removeWhere((s) => s.isEmpty);
    return ToolTileBase(
      title: pending
          ? (web ? l.tavilyTitle : l.aiToolBookContentSearchName)
          : rows.isEmpty
              ? title
              : '$title · ${rows.length}',
      leadingIcon: web ? Icons.public : Icons.menu_book_outlined,
      subtitle: details.isEmpty ? null : details.join('\n'),
      statusColor:
          ToolTileBase.statusColorFor(context, failed ? 'failed' : step.status),
      contentBuilder: rows.isEmpty
          ? null
          : (_) => Material(
              type: MaterialType.transparency,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (web) Text(l.searchWebEvidence),
                  ...rows,
                ],
              )),
    );
  }
}
