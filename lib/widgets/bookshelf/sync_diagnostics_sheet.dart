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
  String _deviceId = '';
  String _deviceName = '';
  List<SyncKnownDeviceInfo> _devices = const [];
  List<SyncDiagnosticEntry> _logs = const [];
  bool _loading = true;
  bool _failed = false;
  bool _offline = false;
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
      if (!current()) return;
      List<SyncKnownDeviceInfo> devices;
      var offline = false;
      try {
        devices = await notifier.listKnownDevices(requireOnline: true);
      } catch (_) {
        devices = const [];
        offline = true;
      }
      if (!current()) return;
      final devName = await notifier.getLocalDeviceName();
      if (!current()) return;
      final logs = await notifier.listSyncLogs(limit: 40);
      if (!current()) return;
      setState(() {
        _deviceId = devId;
        _deviceName = devName;
        _devices = devices;
        _offline = offline;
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

  Future<void> _revokeDevice(SyncKnownDeviceInfo device) async {
    final t = L10n.of(context);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(t.syncRemoveDevice),
        content: Text(
          '${device.deviceName} · ${device.deviceId}\n\n${t.syncRemoveDeviceHint}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t.syncRemoveDevice),
          ),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    try {
      await ref.read(syncProvider.notifier).revokeDevice(device.deviceId);
      if (mounted) AnxToast.show(t.commonSuccess);
    } catch (_) {
      if (mounted) AnxToast.show(t.syncV2Failed);
    }
    if (mounted) await _reload();
  }

  Future<void> _editDeviceName() async {
    final t = L10n.of(context);
    final client = SyncClientFactory.currentClient;
    var name = _deviceName;
    var saving = false;
    String? error;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (ctx, update) {
        Future<void> save() async {
          if (saving || !mounted) return;
          final value = name.trim();
          if (value.isEmpty || value.length > 80) {
            update(() => error = t.cloudDeviceNameLength);
            return;
          }
          update(() {
            saving = true;
            error = null;
          });
          try {
            if (client == null ||
                !identical(client, SyncClientFactory.currentClient)) {
              throw StateError('Cloud session changed');
            }
            await ref.read(syncProvider.notifier).setLocalDeviceName(value);
            if (ctx.mounted) Navigator.pop(ctx, true);
          } catch (_) {
            if (!ctx.mounted) return;
            update(() {
              saving = false;
              error = mounted && ref.read(cloudAuthRevokedProvider)
                  ? t.cloudAccessLost
                  : t.cloudDeviceRenameFailed;
            });
          }
        }

        return AlertDialog(
          scrollable: true,
          title: Text(t.syncV2DeviceNameTitle),
          content: TextFormField(
            initialValue: _deviceName,
            onChanged: (value) => name = value,
            autofocus: true,
            enabled: !saving,
            decoration: InputDecoration(
                border: const OutlineInputBorder(),
                errorText: error,
                errorMaxLines: 5),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx),
              child: Text(t.commonCancel),
            ),
            FilledButton(
              onPressed: saving ? null : save,
              child: Text(t.commonSave),
            ),
          ],
        );
      }),
    );
    if (mounted && saved == true) await _reload();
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
    final revoked = ref.watch(cloudAuthRevokedProvider);
    final sync = ref.read(syncProvider.notifier);

    final activeDevices =
        _devices.where((d) => !d.revoked && d.deviceId != _deviceId).toList();
    final revokedDevices = _devices.where((d) => d.revoked).toList();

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
                : const CircularProgressIndicator(),
          );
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
                  onPressed: !revoked && sync.canRunDiagnosticAction
                      ? _editDeviceName
                      : null,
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
            if (revoked || _offline)
              Text(revoked ? l10n.cloudAccessLost : l10n.cloudDevicesUnavailable)
            else if (activeDevices.isEmpty)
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
              ...activeDevices.map(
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
                          ? () => _revokeDevice(d)
                          : null,
                    ),
                  ),
                ),
              ),
            if (revokedDevices.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(l10n.syncRemovedDevices, style: theme.textTheme.titleSmall),
              for (final d in revokedDevices)
                ListTile(
                  dense: true,
                  title: Text('${d.deviceName} (${d.platform})'),
                  subtitle: Text(d.deviceId),
                ),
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
                final Color badgeColor = switch (entry.level) {
                  'error' => theme.colorScheme.error,
                  'warning' => theme.colorScheme.tertiary,
                  _ => theme.colorScheme.primary,
                };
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
