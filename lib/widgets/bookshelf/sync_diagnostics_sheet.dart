import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webdav/test_webdav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> showSyncDiagnosticsSheet(
  BuildContext context,
  WidgetRef ref,
) async {
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _SyncDiagnosticsSheet(),
  );
}

class _SyncDiagnosticsSheet extends ConsumerStatefulWidget {
  const _SyncDiagnosticsSheet();

  @override
  ConsumerState<_SyncDiagnosticsSheet> createState() =>
      _SyncDiagnosticsSheetState();
}

class _SyncDiagnosticsSheetState extends ConsumerState<_SyncDiagnosticsSheet> {
  String _deviceId = '';
  String _deviceName = '';
  List<SyncKnownDeviceInfo> _devices = const [];
  List<SyncDiagnosticEntry> _logs = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final notifier = ref.read(syncProvider.notifier);
    final devId = await notifier.getLocalDeviceId();
    final devName = await notifier.getLocalDeviceName();
    final devices = await notifier.listKnownDevices();
    final logs = await notifier.listSyncLogs(limit: 40);
    if (!mounted) return;
    setState(() {
      _deviceId = devId;
      _deviceName = devName;
      _devices = devices;
      _logs = logs;
      _loading = false;
    });
  }

  Future<void> _editDeviceName() async {
    final l10n = L10n.of(context);
    final controller = TextEditingController(text: _deviceName);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.syncV2DeviceNameTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(l10n.commonSave),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved != null && saved.isNotEmpty) {
      await ref.read(syncProvider.notifier).setLocalDeviceName(saved);
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.92,
      minChildSize: 0.45,
      builder: (context, scrollController) {
        if (_loading) {
          return const Center(child: CircularProgressIndicator());
        }
        return ListView(
          controller: scrollController,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            Row(
              children: [
                Icon(Icons.monitor_heart_outlined,
                    color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.syncV2DiagnosticsTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: l10n.syncNow,
                  onPressed: _reload,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Card(
              margin: EdgeInsets.zero,
              child: ListTile(
                leading: const Icon(Icons.devices),
                title: Text(_deviceName),
                subtitle: Text('ID: $_deviceId'),
                trailing: IconButton(
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: _editDeviceName,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              l10n.syncV2ConnectedDevices,
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            if (_devices.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  l10n.syncV2NoOtherDevices,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              ..._devices.map(
                (d) => Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    dense: true,
                    leading: const Icon(Icons.smartphone_outlined),
                    title: Text('${d.deviceName} (${d.platform})'),
                    subtitle: Text('${d.deviceId} • ${d.lastSeenIso}'),
                  ),
                ),
              ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.refresh_outlined, size: 18),
                  label: Text(l10n.syncV2CalibreRescanTitle),
                  onPressed: () async {
                    Navigator.pop(context);
                    await ref
                        .read(syncProvider.notifier)
                        .forceCalibreBridgeRescan(ref);
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: Text(l10n.syncV2ResetMetadata),
                  onPressed: () async {
                    await ref.read(syncProvider.notifier).resetSyncV2Metadata();
                    AnxToast.show(l10n.commonSuccess);
                    await _reload();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.swap_vert, size: 18),
                  label: Text(l10n.syncV2LegacyManualTitle),
                  onPressed: () {
                    Navigator.pop(context);
                    chooseDirection(ref);
                  },
                ),
              ],
            ),
            const SizedBox(height: 18),
            Text(
              l10n.syncV2RecentLogs,
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            if (_logs.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  l10n.syncV2NoLogs,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              ..._logs.map((entry) {
                final Color badgeColor;
                switch (entry.level) {
                  case 'error':
                    badgeColor = theme.colorScheme.error;
                    break;
                  case 'warning':
                    badgeColor = Colors.orange;
                    break;
                  default:
                    badgeColor = theme.colorScheme.primary;
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest
                          .withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                      border: Border(
                        left: BorderSide(color: badgeColor, width: 3),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          entry.summary,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (entry.details != null && entry.details!.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              entry.details!,
                              maxLines: 4,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontSize: 11,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        const SizedBox(height: 2),
                        Text(
                          entry.timestampIso,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
          ],
        );
      },
    );
  }
}
