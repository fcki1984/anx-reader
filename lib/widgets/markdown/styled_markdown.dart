import 'package:anx_reader/widgets/markdown/selection_control.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// A custom Markdown widget with theme-aware styling.
/// This widget provides better contrast and readability in both light and dark modes,
/// especially for blockquotes and code blocks that appear in AI chat responses.
class StyledMarkdown extends StatelessWidget {
  final String data;
  final bool selectable;
  final double? fontSize;
  final bool allowRemoteImages;

  const StyledMarkdown({
    super.key,
    required this.data,
    this.selectable = true,
    this.fontSize,
    this.allowRemoteImages = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final baseFontSize = fontSize;
    return SelectableRegion(
      selectionControls: selectionControls(),
      child: GptMarkdown(data,
          followLinkColor: true,
          imageBuilder: allowRemoteImages
              ? null
              : (_, url) => const Icon(Icons.hide_image_outlined, size: 18),
          style:
              baseFontSize != null ? TextStyle(fontSize: baseFontSize) : null,
          onLinkTap: (href, text) {
            final uri = Uri.tryParse(href);
            if (uri != null &&
                uri.host.isNotEmpty &&
                (uri.scheme == 'https' || uri.scheme == 'http')) {
              launchUrlString(href, mode: LaunchMode.externalApplication);
            }
          },
          linkBuilder: (context, text, url, style) => Text.rich(
                text,
                style: style.copyWith(
                  color: theme.colorScheme.primary,
                  decoration: TextDecoration.underline,
                ),
              )),
    );
  }
}
