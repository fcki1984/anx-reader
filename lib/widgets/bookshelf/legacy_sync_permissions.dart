import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Hide credentials embedded in WebDAV URLs, private folders and query tokens.
/// The short account ID distinguishes different folders on the same host.
String? syncAccountLabel(Prefs prefs) {
  final scope = prefs.syncAccountScope;
  if (scope == null) return null;
  final config = prefs.getSyncInfo(SyncProtocol.webdav);
  final url = Uri.tryParse(config['url']);
  return [
    if (url != null && url.hasAuthority && url.host.isNotEmpty)
      url.hasPort ? '${url.host}:${url.port}' : url.host,
    if ((config['username'] as String).trim().isNotEmpty) config['username'],
    '#${scope.substring(0, 8)}',
  ].join(' · ');
}

class LegacySyncPermissions extends StatelessWidget {
  const LegacySyncPermissions({super.key, this.onResolved});
  final VoidCallback? onResolved;

  static bool needsReview(Prefs prefs) =>
      prefs.syncAccountScope != null &&
      (prefs.legacySyncPermissions.isNotEmpty || prefs.hasLegacySyncRecords);

  Future<void> _review(BuildContext context, String scope) async {
    final t = L10n.of(context);
    final prefs = Prefs();
    if (prefs.syncAccountScope != scope || !needsReview(prefs)) return;
    final account = syncAccountLabel(prefs)!;
    final permissions = prefs.legacySyncPermissions;
    final records = prefs.hasLegacySyncRecords;
    bool unchanged() =>
        scope == prefs.syncAccountScope &&
        setEquals(permissions, prefs.legacySyncPermissions) &&
        records == prefs.hasLegacySyncRecords;
    final labels = {
      'syncGeneralSettings': t.syncV2GeneralSettingsTitle,
      'syncAppearanceSettings': t.syncV2AppearanceSettingsTitle,
      'syncAiHistory': t.syncV2AiHistoryTitle,
      'syncAiApiKeys': t.syncV2IncludeApiKeysTitle,
    };
    final adopt = await showDialog<bool>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: prefs,
        builder: (context, _) {
          final current = unchanged();
          final theme = Theme.of(context);
          return AlertDialog(
            title: Text(t.syncLegacyTitle),
            scrollable: true,
            content: !current
                ? Text(t.syncLegacyChanged)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                        Text(t.syncLegacyAccount,
                            style: theme.textTheme.labelLarge),
                        Text(account),
                        const SizedBox(height: 12),
                        Text(t.syncLegacyWarning),
                        if (permissions.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(t.syncLegacyEnabled,
                              style: theme.textTheme.labelLarge),
                          for (final key in permissions)
                            Text('• ${labels[key]}'),
                          if (permissions.contains('syncAiApiKeys'))
                            Text(t.syncV2IncludeApiKeysSubtitle,
                                style: theme.textTheme.bodySmall),
                        ],
                        const SizedBox(height: 12),
                        Text(t.syncLegacyDiscardHint),
                      ]),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(t.commonCancel)),
              if (current) ...[
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(t.syncLegacyDiscard)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(t.syncLegacyAdopt)),
              ],
            ],
          );
        },
      ),
    );
    if (!context.mounted || adopt == null) return;
    try {
      if (!unchanged()) throw StateError('Sync permissions changed');
      await prefs.resolveLegacySyncPermissions(
          accountScope: scope, adopt: adopt);
      if (context.mounted) onResolved?.call();
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(unchanged() ? t.commonFailed : t.syncLegacyChanged)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final prefs = Prefs();
    return ListenableBuilder(
        listenable: prefs,
        builder: (context, _) {
          if (!needsReview(prefs)) return const SizedBox.shrink();
          final scope = prefs.syncAccountScope!;
          return Card(
            child: ListTile(
              leading: const Icon(Icons.manage_accounts_outlined),
              title: Text(t.syncLegacyTitle),
              subtitle: Text(t.syncLegacySummary),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _review(context, scope),
            ),
          );
        });
  }
}
