import 'package:anx_reader/service/sync/v2/retired_devices.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/toast/common.dart';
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
    builder: (_) => ListenableBuilder(
      listenable: Prefs(),
      builder: (context, _) => _SyncDiagnosticsSheet(
        key: ValueKey(Prefs().syncAccountScope),
      ),
    ),
  );
}

class _SyncDiagnosticsSheet extends ConsumerStatefulWidget {
  const _SyncDiagnosticsSheet({super.key});

  @override
  ConsumerState<_SyncDiagnosticsSheet> createState() =>
      _SyncDiagnosticsSheetState();
}

class _SyncDiagnosticsSheetState extends ConsumerState<_SyncDiagnosticsSheet> {
  Map<String, String> _removed = {};
  String _deviceId = '';
  String _deviceName = '';
  List<SyncKnownDeviceInfo> _devices = const [];
  List<SyncDiagnosticEntry> _logs = const [];
  bool _loading = true;
  bool _failed = false;
  int _load = 0;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final notifier = ref.read(syncProvider.notifier);
    final account = Prefs().syncAccountScope;
    final load = ++_load;
    bool current() =>
        mounted && load == _load && account == Prefs().syncAccountScope;
    if (_failed) setState(() => _loading = true);
    try {
      final devId = await notifier.getLocalDeviceId();
      final devName = await notifier.getLocalDeviceName();
      if (!current()) return;
      final devices = await notifier.listKnownDevices();
      final removed = await notifier.removedDevices();
      if (!current()) return;
      final logs = await notifier.listSyncLogs(limit: 40);
      if (!current()) return;
      setState(() {
        _deviceId = devId;
        _deviceName = devName;
        _removed = removed;
        _devices =
            devices.where((d) => !removed.containsKey(d.deviceId)).toList();
        _logs = logs;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _changeDevice(String id, String name,
      {required bool remove}) async {
    final t = L10n.of(context);
    final account = Prefs().syncAccountScope;
    final action = remove ? t.syncRemoveDevice : t.syncRestoreDevice;
    final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                scrollable: true,
                title: Text(action),
                content: Text(
                    '$name · $id\n\n${remove ? t.syncRemoveDeviceHint : t.syncRestoreDeviceHint}'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(t.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(action)),
                ]));
    if (!mounted || confirm != true || account != Prefs().syncAccountScope)
      return;
    try {
      await ref
          .read(syncProvider.notifier)
          .setDeviceRemoved(id, remove: remove);
    } catch (error) {
      if (mounted) {
        AnxToast.show(switch (error) {
          TransferSourceFirst() => t.syncTransferFirst,
          UnsupportedError() => t.syncConnectionUnavailable,
          SyncPreconditionFailedException() => t.syncV2ErrorConflict,
          _ => t.syncV2Failed,
        });
      }
    }
    if (mounted) await _reload();
  }

  Future<void> _editDeviceName() async {
    final l10n = L10n.of(context);
    var name = _deviceName;
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.syncV2DeviceNameTitle),
        content: TextFormField(
          initialValue: _deviceName,
          onChanged: (value) => name = value,
          autofocus: true,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, name.trim()),
            child: Text(l10n.commonSave),
          ),
        ],
      ),
    );
    if (mounted && saved != null && saved.isNotEmpty) {
      try {
        await ref.read(syncProvider.notifier).setLocalDeviceName(saved);
        if (mounted) await _reload();
      } catch (_) {
        if (mounted) AnxToast.show(l10n.commonFailed);
      }
    }
  }

  Future<void> _confirmReset() async {
    final notifier = ref.read(syncProvider.notifier);
    if (!notifier.canResetSyncV2) return;
    final account = Prefs().syncAccountScope;
    if (SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    final client = SyncClientFactory.currentClient;
    if (client == null) return;
    final t = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t.syncV2ResetMetadata),
        scrollable: true,
        content: Text(t.syncV2ResetMetadataWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.syncV2ResetMetadata),
          ),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        account != Prefs().syncAccountScope ||
        !identical(client, SyncClientFactory.currentClient)) {
      return;
    }
    try {
      final reset = await notifier.resetSyncV2Metadata();
      if (!mounted || !reset) return;
      AnxToast.show(t.commonSuccess);
      await _reload();
    } catch (_) {
      if (mounted) AnxToast.show(t.commonFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    ref.watch(syncProvider.select((state) => state.isSyncing));
    final sync = ref.read(syncProvider.notifier);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.92,
      minChildSize: 0.45,
      builder: (context, scrollController) {
        if (_loading) {
          return Center(
              child: MediaQuery.disableAnimationsOf(context)
                  ? Icon(Icons.hourglass_top,
                      semanticLabel: MaterialLocalizations.of(context)
                          .refreshIndicatorSemanticLabel)
                  : const CircularProgressIndicator());
        }
        if (_failed) {
          return Center(
            child: TextButton.icon(
              onPressed: _reload,
              icon: const Icon(Icons.refresh),
              label: Text('${l10n.syncV2ReadError} · ${l10n.commonRetry}'),
            ),
          );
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
                    style: theme.textTheme.titleLarge,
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
                    trailing: IconButton(
                        tooltip: l10n.syncRemoveDevice,
                        icon: const Icon(Icons.link_off),
                        onPressed: sync.canRunDiagnosticAction
                            ? () => _changeDevice(d.deviceId, d.deviceName,
                                remove: true)
                            : null),
                  ),
                ),
              ),
            if (_removed.isNotEmpty) ...[
              Text(l10n.syncRemovedDevices, style: theme.textTheme.titleSmall),
              for (final d in _removed.entries)
                ListTile(
                    title: Text(d.value),
                    subtitle: Text(d.key),
                    trailing: TextButton(
                        onPressed: sync.canRunDiagnosticAction
                            ? () => _changeDevice(d.key, d.value, remove: false)
                            : null,
                        child: Text(l10n.syncRestoreDevice))),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: Text(l10n.syncV2ResetMetadata),
                  onPressed: sync.canResetSyncV2 ? _confirmReset : null,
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
                    badgeColor = theme.colorScheme.tertiary;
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
