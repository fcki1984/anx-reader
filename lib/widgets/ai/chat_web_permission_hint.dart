import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:flutter/material.dart';

/// The globe grants permission to this chat. Configuring either service here
/// does not toggle the globe or dispatch a query.
class ChatWebPermissionHint extends StatelessWidget {
  const ChatWebPermissionHint({
    super.key,
    required this.tools,
    required this.onChanged,
    required this.onEditTools,
    required this.enabled,
  });

  final SessionTools tools;
  final VoidCallback onChanged;
  final VoidCallback onEditTools;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final config = TavilySettings.load();
    final String label;
    VoidCallback? configure;
    if (tools.allOff) {
      label = l.chatWebToolsOff;
      configure = onEditTools;
    } else if (!config.available) {
      label = !config.enabled
          ? l.chatWebServiceOff
          : config.cloudScope != null
              ? l.cloudServicesFailed
              : config.endpoint == null
                  ? l.chatWebServiceUrl
                  : l.chatWebServiceKey;
      configure = () async {
        await Navigator.push(context,
            MaterialPageRoute<void>(builder: (_) => const TavilySearchPage()));
        if (context.mounted) onChanged();
      };
    } else if (SearchAgent.web.providerFor(tools.id) == null) {
      label = l.chatWebAgentNeeded;
      configure = () async {
        await showSearchAgentSettings(context, SearchAgent.web,
            sessionId: tools.id);
        if (context.mounted) onChanged();
      };
    } else {
      label = tools.web ? l.chatWebAllowed : l.chatWebOff;
    }
    final theme = Theme.of(context);
    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: InkWell(
        key: const ValueKey('chat-web-permission-hint'),
        onTap: enabled ? configure : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.public_outlined, size: 14),
            const SizedBox(width: 4),
            Flexible(
              child: Text(label,
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: configure == null
                          ? theme.colorScheme.onSurfaceVariant
                          : theme.colorScheme.primary)),
            ),
            if (configure != null) const Icon(Icons.chevron_right, size: 16),
          ]),
        ),
      ),
    );
  }
}
