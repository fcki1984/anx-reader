import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';

String _label(L10n t, String group) => switch (group) {
      'ai' => t.syncPreferenceAi,
      'translate' => t.syncPreferenceTranslation,
      'tts' => t.syncPreferenceNarration,
      'search' => t.syncPreferenceSearch,
      _ => throw ArgumentError.value(group),
    };

String _targets(CloudServiceConfig config) {
  if (config['providers'] case List providers) {
    return providers
        .where((p) => p['enabled'] == true)
        .map((p) =>
            '${p["name"]} · ${(p["models"] as List).join(", ")}\n${p["baseUrl"]}')
        .join('\n');
  }
  return [
    for (final field in [
      'provider',
      'effectiveModel',
      'engine',
      'model',
      'voice'
    ])
      if (config[field] case String value when value.isNotEmpty) value,
    config['baseUrl'],
  ].join(' · ');
}

String cloudServicesSummary(L10n t) {
  final chosen = [
    for (final group in CloudServiceProfile.groups)
      if (CloudServiceProfile.selected(group) case final config?)
        '${_label(t, group)} · ${_targets(config)}'
  ];
  return chosen.isEmpty ? t.cloudServicesAbout : chosen.join('\n');
}

class CloudServicesPage extends StatefulWidget {
  const CloudServicesPage({super.key});
  @override
  State<CloudServicesPage> createState() => _CloudServicesPageState();
}

class _CloudServicesPageState extends State<CloudServicesPage> {
  CloudServicePreview? _preview;
  final _cancel = CancelToken();
  bool _busy = false;
  bool _failed = false;

  @override
  void dispose() {
    _cancel.cancel();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await task();
    } catch (_) {
      _preview = null;
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _choose(String group, {required bool stop}) async {
    final t = L10n.of(context);
    final preview = _preview;
    final choice =
        stop ? CloudServiceProfile.selected(group) : preview?.group(group);
    if (choice == null) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_label(t, group)),
        scrollable: true,
        content: Text(stop
            ? t.cloudServicesRestore
            : '${t.cloudServicesInfo}\n\n${_targets(choice)}'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(t.commonCancel)),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(t.commonConfirm)),
        ],
      ),
    );
    if (!mounted || accepted != true) return;
    await _run(() => stop
        ? CloudServiceProfile.disable(group)
        : CloudServiceProfile.confirm(preview!, {group}));
  }

  Widget _service(L10n t, String group, bool connected) {
    final current = CloudServiceProfile.selected(group);
    final next = _preview?.group(group);
    final unchanged =
        current != null && _preview?.matches(group, current) == true;
    final stale = CloudServiceProfile.changed(group) ||
        (current != null && _preview != null && !unchanged);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_label(t, group),
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          if (current == null)
            Text(t.cloudServicesDisabled)
          else ...[
            Text(t.cloudServicesCurrent),
            Text(_targets(current)),
            if (stale)
              Text(t.cloudServicesChanged,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            TextButton(
              key: ValueKey('stop-$group'),
              onPressed: _busy ? null : () => _choose(group, stop: true),
              child: Text(t.cloudServicesStop),
            ),
          ],
          if (_preview != null && connected && (!unchanged || stale)) ...[
            const Divider(),
            if (next == null)
              Text(t.cloudServicesUnavailable)
            else ...[
              Text(_targets(next)),
              const SizedBox(height: 8),
              FilledButton.tonal(
                key: ValueKey('use-$group'),
                onPressed: _busy ? null : () => _choose(group, stop: false),
                child: Text(t.cloudServicesAdopt),
              ),
            ],
          ],
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(t.cloudServicesTitle)),
      body: ListenableBuilder(
        listenable: Listenable.merge([Prefs(), CloudServiceProfile.changes]),
        builder: (context, _) {
          final connected = CloudServiceProfile.connected;
          return ListView(padding: const EdgeInsets.all(16), children: [
            Text(t.cloudServicesAbout),
            if (connected) Text(Prefs().cloudServerUrl),
            const SizedBox(height: 12),
            Text(t.cloudServicesInfo),
            if (!connected) Text(t.cloudServicesPaused),
            if (_failed) Text(t.cloudServicesFailed),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy || !connected
                  ? null
                  : () => _run(() async {
                        _preview = await CloudServiceProfile.preview(
                            cancelToken: _cancel);
                      }),
              icon: const Icon(Icons.refresh),
              label: Text(t.cloudServicesPreview),
            ),
            if (_busy) const LinearProgressIndicator(),
            for (final group in CloudServiceProfile.groups)
              _service(t, group, connected),
          ]);
        },
      ),
    );
  }
}
