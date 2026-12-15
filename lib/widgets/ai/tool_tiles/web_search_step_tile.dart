import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'tool_tile_base.dart';

class WebSearchStepTile extends StatelessWidget {
  const WebSearchStepTile({super.key, required this.step});

  final ParsedToolStep step;

  static List? _pages(String? output) {
    if (output == null) return null;
    try {
      if (jsonDecode(output)
          case {
            'data': {'source': 'web', 'results': List results},
          }) {
        return results;
      }
    } on FormatException {
      // A partial or damaged history entry has no usable web links.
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

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final pages = _pages(step.output);
    final links = <Widget>[];
    for (final page in pages ?? const []) {
      if (page is! Map) continue;
      final uri = webUri(page['url']);
      if (uri == null) continue;
      final title = page['title'];
      links.add(ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(title is String ? title : uri.host,
            maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(uri.host, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: const Icon(Icons.open_in_new, size: 18),
        onTap: () => _open(context, uri),
      ));
    }
    final pending = step.status == 'pending';
    final failed = !pending && (step.status == 'failed' || pages == null);
    return ToolTileBase(
      title: pending
          ? l.tavilyTitle
          : failed
              ? l.tavilyFailed
              : links.isEmpty
                  ? l.tavilyEmpty
                  : '${l.tavilySources} · ${links.length}',
      leadingIcon: Icons.public,
      statusColor:
          ToolTileBase.statusColorFor(context, failed ? 'failed' : step.status),
      contentBuilder: links.isEmpty
          ? null
          : (_) => Material(
              type: MaterialType.transparency, child: Column(children: links)),
    );
  }
}
