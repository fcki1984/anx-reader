import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/sort_field.dart';
import 'package:anx_reader/enums/sort_order.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/retired_devices.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/bookshelf/legacy_sync_permissions.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final _sourceName = FutureProvider.autoDispose.family<String?, String>(
  (ref, account) {
    // A normal sync can pick up a source change made on another device.
    ref.watch(syncProvider.select((state) => state.isSyncing));
    return ref.read(syncProvider.notifier).settingsSourceName();
  },
);

typedef _Access = ({
  String account,
  bool general,
  bool appearance,
  String groups
});

_Access? _access() {
  final prefs = Prefs();
  final account = prefs.syncAccountScope;
  if (!prefs.webdavStatus || account == null) {
    return null;
  }
  return (
    account: account,
    general: prefs.syncGeneralSettings,
    appearance: prefs.syncAppearanceSettings,
    groups: syncPreferenceGroups
        .where(PreferenceAccess.current().enabled)
        .map((group) => group.name)
        .join(','),
  );
}

class SettingsSourceTile extends StatelessWidget {
  const SettingsSourceTile({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Prefs(),
        builder: (context, _) {
          final access = _access();
          if (access == null) return const SizedBox.shrink();
          final t = L10n.of(context);
          final enabled =
              access.general || access.appearance || access.groups.isNotEmpty;
          return Consumer(builder: (context, ref, _) {
            final name =
                enabled ? ref.watch(_sourceName(access.account)) : null;
            return Card(
              child: ListTile(
                leading: const Icon(Icons.devices_outlined),
                trailing: const Icon(Icons.chevron_right),
                title: Text(t.syncSourceTitle),
                subtitle: Text(name == null
                    ? t.syncSourcePermission
                    : name.when(
                        data: (value) => value == null
                            ? t.syncSourceNotSet
                            : t.syncSourceCurrent(value),
                        error: (error, _) => error is UnsupportedError
                            ? t.syncSourceUnsupported
                            : t.syncSourceLoadFailed,
                        loading: () => t.syncSourcePick)),
                onTap: !enabled
                    ? () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => const PreferenceSyncPage()))
                    : () async {
                        if (access != _access()) return;
                        await showModalBottomSheet<void>(
                          context: context,
                          useSafeArea: true,
                          isScrollControlled: true,
                          constraints: const BoxConstraints(maxWidth: 560),
                          backgroundColor:
                              Theme.of(context).colorScheme.surface,
                          builder: (_) => _SourceSheet(access),
                        );
                        if (context.mounted && access == _access()) {
                          ref.invalidate(_sourceName(access.account));
                        }
                      },
              ),
            );
          });
        },
      );
}

class _SourceSheet extends ConsumerStatefulWidget {
  const _SourceSheet(this.access);

  final _Access access;

  @override
  ConsumerState<_SourceSheet> createState() => _SourceSheetState();
}

enum _SourceFailure { unavailable, unsupported, removed }

class _SourceSheetState extends ConsumerState<_SourceSheet> {
  SettingsSourceView? _view;
  String? _selected;
  final _paused = <SourceGroup>{};
  final _following = <PreferenceGroup>{};
  bool _expired = false;
  _SourceFailure? _failure;
  bool _conflict = false;
  bool _saving = false;

  bool get _valid => !_expired && widget.access == _access();

  @override
  void initState() {
    super.initState();
    Prefs().addListener(_checkAccess);
    _load();
  }

  @override
  void dispose() {
    Prefs().removeListener(_checkAccess);
    super.dispose();
  }

  // A fast A → B → A switch must also invalidate the old preview.
  void _checkAccess() {
    if (!_expired && !_valid) setState(() => _expired = true);
  }

  void _showFailure(Object error) {
    if (!mounted || !_valid) return;
    setState(() => _failure = switch (error) {
          DeviceRemoved() => _SourceFailure.removed,
          UnsupportedError() => _SourceFailure.unsupported,
          _ => _SourceFailure.unavailable,
        });
  }

  Future<void> _load() async {
    if (!_valid) return;
    setState(() {
      _failure = null;
      _view = null;
    });
    try {
      final view =
          await ref.read(syncProvider.notifier).previewSettingsSource();
      if (!mounted || !_valid) return;
      if (!view.devices.any((d) => d.id == view.localId)) {
        throw const FormatException('Missing local device');
      }
      setState(() {
        _view = view;
        _selected = view.sourceId;
        _paused
          ..clear()
          ..addAll(view.paused);
        _following
          ..clear()
          ..addAll(view.followed);
      });
    } catch (error) {
      _showFailure(error);
    }
  }

  Future<void> _save({bool remove = false}) async {
    final view = _view;
    if (view == null || _saving || !_valid) return;
    final id = remove ? null : _selected;
    final t = L10n.of(context);
    if (view.sourceId != null && id != view.sourceId) {
      final confirm = await showDialog<bool>(
          context: context,
          builder: (context) => ListenableBuilder(
              listenable: Prefs(),
              builder: (context, _) {
                final valid = _valid;
                return AlertDialog(
                  scrollable: true,
                  title: Text(!valid
                      ? t.syncSourceLocalChanged
                      : remove
                          ? t.syncSourceRemovePrompt
                          : t.syncSourceSwitchPrompt(
                              _name(id!), _name(view.sourceId!))),
                  content: valid
                      ? Text(remove
                          ? t.syncSourceRemoveEffect
                          : t.syncSourceSwitchEffect)
                      : null,
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(t.commonCancel),
                    ),
                    if (valid)
                      FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(
                            remove ? t.syncSourceRemove : t.syncSourceSwitch),
                      ),
                  ],
                );
              }));
      if (confirm != true || !mounted || !_valid) return;
    }
    setState(() => _saving = true);
    try {
      if (!remove) {
        view.selectFollowing(Set.of(_following));
      }
      await ref.read(syncProvider.notifier).saveSettingsSource(
            view,
            sourceId: id,
            paused: remove ? view.paused : Set.of(_paused),
          );
      if (!mounted || !_valid) return;
      if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
    } on SyncPreconditionFailedException {
      if (!mounted || !_valid) return;
      _conflict = true;
      // Only reread. Never reuse this confirmation against a new revision.
      await _load();
    } catch (error) {
      _showFailure(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _name(String id) {
    final devices = _view!.devices;
    final name = devices.where((d) => d.id == id).firstOrNull?.name;
    if (name == null || name.trim().isEmpty) return id;
    if (!devices.any((d) => d.name == name && d.id != id)) return name;
    // Device names are editable. Distinguish two installations named alike.
    final short = id.length > 8 ? id.substring(id.length - 8) : id;
    return '$name · $short';
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final view = _view;
    final account = syncAccountLabel(Prefs());
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .92),
        child: SingleChildScrollView(
          key: ValueKey((_conflict, _view?.revision)),
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(children: [
                Icon(Icons.cloud_outlined,
                    size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(
                        [t.syncV2Center, if (_valid && account != null) account]
                            .join(' · '),
                        style: theme.textTheme.labelMedium
                            ?.copyWith(color: theme.colorScheme.primary))),
                IconButton(
                    tooltip:
                        MaterialLocalizations.of(context).closeButtonTooltip,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close)),
              ]),
              if (!_valid)
                Text(t.syncSourceLocalChanged)
              else if (_failure != null) ...[
                Text(switch (_failure) {
                  _SourceFailure.removed => t.syncDeviceRemovedHint,
                  _SourceFailure.unsupported => t.syncSourceUnsupported,
                  _ => t.syncSourceLoadFailed
                }),
                const SizedBox(height: 12),
                OutlinedButton(onPressed: _load, child: Text(t.commonRefresh)),
              ] else if (view == null)
                const LinearProgressIndicator()
              else
                AbsorbPointer(
                  absorbing: _saving,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: _preview(view, t, theme),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _preview(SettingsSourceView view, L10n t, ThemeData theme) {
    final local = view.devices.firstWhere((d) => d.id == view.localId);
    final selected = view.devices.where((d) => d.id == _selected).firstOrNull;
    final here = selected == local;
    final current = _selected == view.sourceId;
    final groups = SourceGroup.values.where(view.allowed.contains);
    final followed = groups.where((g) => !_paused.contains(g));
    final ready = selected != null && _eligible(view, selected);
    final preferenceGroups =
        syncPreferenceGroups.where(view.preferenceGroups.contains);
    final missing = current &&
        selected != null &&
        !here &&
        _groups(selected, view).isEmpty &&
        !_hasPreferences(selected);
    final peers = view.devices
        .where((d) => d.id != view.localId && d.id != _selected && d.supported);
    final changed = !current ||
        !setEquals(_paused, view.paused) ||
        !setEquals(_following, view.followed);
    final colors = theme.colorScheme;
    final note =
        theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant);
    return [
      Text(t.syncSourceChoose, style: theme.textTheme.titleLarge),
      if (_conflict)
        Semantics(
          liveRegion: true,
          child: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(t.syncSourceChanged,
                style: TextStyle(color: colors.error)),
          ),
        ),
      const SizedBox(height: 12),
      LayoutBuilder(builder: (context, limits) {
        final two =
            limits.maxWidth >= MediaQuery.textScalerOf(context).scale(296);
        final cards = [
          for (final device in view.devices) _device(view, device, t, theme)
        ];
        final first = two ? cards.length % 2 : cards.length;
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (int i = 0; i < first; ++i) ...[
                if (i > 0) const SizedBox(height: 10),
                cards[i],
              ],
              for (int i = first; i < cards.length; i += 2) ...[
                if (i > 0) const SizedBox(height: 10),
                IntrinsicHeight(
                    child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                      Expanded(child: cards[i]),
                      const SizedBox(width: 10),
                      Expanded(child: cards[i + 1]),
                    ])),
              ],
            ]);
      }),
      const SizedBox(height: 16),
      if (view.sourceId == null &&
          _selected == null &&
          (view.paused.isNotEmpty ||
              view.preferenceGroups.difference(view.followed).isNotEmpty)) ...[
        Text(t.syncPausedPrivate),
        for (final g in groups.where(view.paused.contains))
          CheckboxListTile(
              value: !_paused.contains(g),
              title: Text(_label(t, g)),
              onChanged: (v) => setState(() {
                    if (v == true) {
                      _paused.remove(g);
                    } else {
                      _paused.add(g);
                    }
                  })),
        for (final g
            in preferenceGroups.where((g) => !view.followed.contains(g)))
          CheckboxListTile(
              value: _following.contains(g),
              title: Text(preferenceGroupLabel(g, t)),
              onChanged: (v) => setState(() {
                    if (v == true) {
                      _following.add(g);
                    } else {
                      _following.remove(g);
                    }
                  })),
        FilledButton(
            onPressed: changed && !_saving ? _save : null,
            child: Text(t.syncSourceSave)),
      ],
      if (!ready)
        Text(_selected == null ? t.syncSourcePick : t.syncSourceUnavailable)
      else ...[
        if (missing)
          Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(t.syncSourceUnavailable)),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10,
          children: [
            Semantics(
              liveRegion: true,
              child: Text(
                  here
                      ? t.syncSourceProvides
                      : t.syncSourceFollowCount(
                          followed.length + _following.length),
                  style: theme.textTheme.titleSmall),
            ),
            if (!here && groups.isNotEmpty)
              Text(t.syncSourceCompare, style: note),
          ],
        ),
        const SizedBox(height: 8),
        if (groups.isNotEmpty)
          Material(
            color: colors.surfaceContainerLow,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              side: BorderSide(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(children: [
              for (final group in groups) ...[
                if (group != groups.first)
                  const Divider(height: 1, indent: 14, endIndent: 14),
                _GroupPreview(
                  key: ValueKey((selected.id, group)),
                  local: local,
                  source: selected,
                  group: group,
                  enabled: !_paused.contains(group),
                  onChanged: (value) => setState(() {
                    if (value) {
                      _paused.remove(group);
                    } else {
                      _paused.add(group);
                    }
                  }),
                ),
              ],
            ]),
          ),
        if (preferenceGroups.isNotEmpty) ...[
          if (!here)
            Padding(
              padding: const EdgeInsets.only(top: 14, bottom: 6),
              child: Text(t.syncPreferenceFollow,
                  style: theme.textTheme.titleSmall),
            ),
          if (!here && !current) Text(t.syncPreferenceFirstUpload, style: note),
          for (final group in preferenceGroups) ...[
            SwitchListTile.adaptive(
              key: ValueKey('follow-preference-${group.name}'),
              contentPadding: EdgeInsets.zero,
              title: Text(preferenceGroupLabel(group, t)),
              subtitle: Text((selected.preferenceCounts[group] ?? 0) > 0
                  ? '${t.syncPreferenceItems} · ${selected.preferenceCounts[group]}'
                  : here
                      ? t.syncSourceNoValues
                      : t.syncSourceMissing),
              value: _following.contains(group),
              onChanged: (value) => setState(() {
                if (value) {
                  _following.add(group);
                } else {
                  _following.remove(group);
                }
              }),
            ),
            if (!here && _following.contains(group)) ...[
              if (selected.unavailable[group] case final fields?)
                Text(
                    '${fields.map((key) => preferenceFieldLabel(key, t)).join(" · ")} · ${t.syncPreferenceMissing}',
                    style: note),
              if (selected.comparison.containsKey(group) ||
                  (group == PreferenceGroup.reading &&
                      selected.unavailable.containsKey(group)))
                _PreferenceComparison(
                    group: group, local: local, source: selected),
            ],
          ],
        ],
        const SizedBox(height: 12),
        Text(here ? t.syncPublishedGroups : t.syncSourceFollowHint,
            style: theme.textTheme.bodyMedium),
      ],
      if (peers.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text(t.syncSourcePeers, style: note),
        Text(peers.map((d) => _name(d.id)).join(' · ')),
      ],
      const SizedBox(height: 12),
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.verified_user_outlined,
            size: 17, color: colors.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(child: Text(t.syncSourceLimits, style: note)),
      ]),
      const SizedBox(height: 6),
      Text(t.syncSourceUpgrade, style: note),
      const SizedBox(height: 14),
      if (_saving)
        const LinearProgressIndicator()
      else ...[
        if (ready && (!here || !current || changed))
          FilledButton(
            onPressed: changed &&
                    (here ||
                        current ||
                        followed.isNotEmpty ||
                        _following.isNotEmpty)
                ? _save
                : null,
            child: Text(
                current
                    ? t.syncSourceSave
                    : here
                        ? t.syncSourceSetHere
                        : t.syncSourceFollow(_name(selected.id)),
                textAlign: TextAlign.center),
          ),
        if (view.sourceId != null)
          TextButton(
            onPressed: () => _save(remove: true),
            child: Text(t.syncSourceRemove),
          ),
      ],
    ];
  }

  bool _hasPreferences(SourceDevice device) =>
      device.preferenceCounts.values.any((count) => count > 0);

  bool _eligible(SettingsSourceView view, SourceDevice device) =>
      (view.allowed.isNotEmpty || view.preferenceGroups.isNotEmpty) &&
      (device.id == view.localId ||
          (device.supported &&
              (device.id == view.sourceId ||
                  _groups(device, view).isNotEmpty ||
                  _hasPreferences(device))));

  Set<SourceGroup> _groups(SourceDevice device, SettingsSourceView view) => {
        for (final key in device.values.keys)
          if (managedPreference(key) && view.allowed.contains(sourceGroup(key)))
            sourceGroup(key),
      };

  Widget _device(
      SettingsSourceView view, SourceDevice device, L10n t, ThemeData theme) {
    final local = device.id == view.localId;
    final current = device.id == view.sourceId;
    final selected = device.id == _selected;
    final enabled = _eligible(view, device);
    final colors = theme.colorScheme;
    final groups = _groups(device, view);
    final time = device.uploadedAt?.toLocal();
    final dates = MaterialLocalizations.of(context);
    final name = [
      _name(device.id),
      if (local) t.syncReadingHere,
      if (current) t.syncSourcePrimaryTag
    ].join(' · ');
    final summary = theme.textTheme.bodySmall?.copyWith(
        color: selected ? colors.onPrimaryContainer : colors.onSurfaceVariant);
    return Semantics(
      selected: selected,
      button: true,
      enabled: enabled,
      child: Material(
        color: selected ? colors.primaryContainer : colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(15),
            side: BorderSide(
                color: selected ? colors.primary : colors.outlineVariant)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('source-${device.id}'),
          onTap: enabled ? () => setState(() => _selected = device.id) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(
                    local
                        ? Icons.my_location_outlined
                        : Icons.devices_other_outlined,
                    size: 17,
                    color: selected
                        ? colors.onPrimaryContainer
                        : colors.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                    child: Text(name,
                        style: theme.textTheme.titleSmall?.copyWith(
                            color: selected
                                ? colors.onPrimaryContainer
                                : colors.onSurface))),
                if (selected)
                  Icon(Icons.check, size: 18, color: colors.onPrimaryContainer),
              ]),
              const SizedBox(height: 4),
              if (device.supported && time != null)
                Text(
                    '${dates.formatCompactDate(time)}\n${t.syncSourceUploaded(dates.formatTimeOfDay(TimeOfDay.fromDateTime(time), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context)))}',
                    style: theme.textTheme.bodySmall)
              else if (device.supported &&
                  !local &&
                  (groups.isNotEmpty || _hasPreferences(device)))
                Text(t.syncSourceNoUpload, style: summary),
              if (!local && !device.supported)
                Text(t.syncSourceOld, style: summary)
              else if (groups.isEmpty && !_hasPreferences(device))
                Text(
                    local || current
                        ? t.syncSourceNoValues
                        : t.syncSourceSetThere,
                    style: summary)
              else
                Wrap(spacing: 8, runSpacing: 2, children: [
                  for (final group in groups)
                    Text(_label(t, group), style: summary),
                  for (final entry in device.preferenceCounts.entries)
                    if (entry.value > 0 &&
                        view.preferenceGroups.contains(entry.key))
                      Text(preferenceGroupLabel(entry.key, t), style: summary),
                ]),
            ]),
          ),
        ),
      ),
    );
  }
}

String _label(L10n t, SourceGroup group) => switch (group) {
      SourceGroup.general => t.syncSourceGeneral,
      SourceGroup.models => t.syncSourceModels,
      SourceGroup.translation => t.translationServiceConfiguration,
      SourceGroup.appearance => t.syncSourceStyle,
    };

class _PreferenceComparison extends StatelessWidget {
  const _PreferenceComparison(
      {required this.group, required this.local, required this.source});
  final PreferenceGroup group;
  final SourceDevice local;
  final SourceDevice source;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final old = local.comparison[group] ?? const <String, dynamic>{};
    final incoming = source.comparison[group] ?? const <String, dynamic>{};
    final next = {...old, ...incoming};
    final missing = source.unavailable[group] ?? const <String>{};
    final keys = {
      ...incoming.keys,
      if (group == PreferenceGroup.reading) ...missing
    };
    if (keys.contains('pageTurnStyle')) keys.remove('pageCurlEnabled');
    return ExpansionTile(
      key: ValueKey('preview-${group.name}-${source.id}'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsetsDirectional.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      title: Text(t.syncSourceCompare,
          style: Theme.of(context).textTheme.titleSmall),
      children: [
        if (group == PreferenceGroup.reading && next.containsKey('readTheme'))
          _PaperSample(values: next),
        for (final key in keys)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
                '${preferenceFieldLabel(key, t)} · ${_describe(context, old, key)} → '
                '${missing.contains(key) && !incoming.containsKey(key) ? t.syncSourceKeep : _describe(context, next, key)}'),
          ),
      ],
    );
  }
}

/// Show only the effective ink and paper. This must not load a path from
/// the remote snapshot, even when the background image is missing locally.
class _PaperSample extends StatelessWidget {
  const _PaperSample({required this.values});
  final Map<String, dynamic> values;

  @override
  Widget build(BuildContext context) {
    final theme = values['readTheme'];
    if (theme is! Map || theme['value'] is! String)
      return const SizedBox.shrink();
    final data = jsonDecode(theme['value'] as String);
    if (data is! Map ||
        data['backgroundColor'] is! String ||
        data['textColor'] is! String) return const SizedBox.shrink();
    final background = int.tryParse(data['backgroundColor'], radix: 16);
    final ink = int.tryParse(data['textColor'], radix: 16);
    if (background == null || ink == null) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
      decoration: BoxDecoration(
          border:
              Border.all(color: Theme.of(context).colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(12),
          color: Color(background)),
      child: Text('Aa    ·    ${L10n.of(context).readingPageTheme}',
          key: const ValueKey('preview-paper-ink'),
          style: Theme.of(context)
              .textTheme
              .titleMedium
              ?.copyWith(color: Color(ink))),
    );
  }
}

class _GroupPreview extends StatelessWidget {
  const _GroupPreview({
    super.key,
    required this.local,
    required this.source,
    required this.group,
    required this.enabled,
    required this.onChanged,
  });

  final SourceDevice local;
  final SourceDevice source;
  final SourceGroup group;
  final bool enabled;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final here = source == local;
    final keys = {...source.values.keys, ...local.values.keys}
        .where((key) => managedPreference(key) && sourceGroup(key) == group)
        .toList();
    // Older builds stored a sliding turn and a separate curl flag.
    // Preview the resulting gesture instead of exposing that wire format.
    const turn = 'pageTurnStyle';
    if (source.values.containsKey(turn) &&
        source.values.containsKey('pageCurlEnabled')) {
      keys.remove('pageCurlEnabled');
    }
    final applied = {...local.values, ...source.values};
    // Prefer a changed value in the folded summary, then unchanged values,
    // then settings present only on this device.
    int order(String key) {
      if (!source.values.containsKey(key)) return 3;
      if (key == turn &&
          _describe(context, local.values, turn) !=
              _describe(context, applied, turn)) {
        return 0;
      }
      if (jsonEncode(local.values[key]) == jsonEncode(source.values[key])) {
        return 2;
      }
      if (key == 'pageTurnStyle' ||
          key == 'translateService' ||
          key.startsWith(aiDefaultModelPrefix)) {
        return 0;
      }
      return 1;
    }

    keys.sort((a, b) => order(a).compareTo(order(b)));
    Widget comparison(String key) {
      final label = _field(t, key);
      final before = _describe(context, local.values, key);
      final provided = source.values.containsKey(key);
      var after = !enabled
          ? t.syncSourceKeep
          : !provided
              ? t.syncSourceMissing
              : _describe(context, applied, key);
      if (after == before &&
          after == t.syncSourcePrivate &&
          jsonEncode(local.values[key]) != jsonEncode(source.values[key])) {
        after = t.syncSourceDifferent;
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (label != _label(t, group))
          Text(label, style: theme.textTheme.labelSmall),
        Text.rich(
            TextSpan(children: [
              if (!here) TextSpan(text: '$before → '),
              TextSpan(
                text: after,
                style: enabled && provided
                    ? TextStyle(
                        color: theme.colorScheme.primary,
                        fontWeight: FontWeight.w600)
                    : null,
              ),
            ]),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ]);
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        horizontalTitleGap: 8,
        leading: Checkbox(
          key: ValueKey('follow-${group.name}'),
          value: enabled,
          onChanged: (value) => onChanged!(value!),
        ),
        title: Text(_label(t, group), style: theme.textTheme.titleSmall),
        subtitle: keys.isEmpty
            ? Text(here ? t.syncSourceNoValues : t.syncSourceMissing)
            : comparison(keys.first),
        onTap: () => onChanged!(!enabled),
      ),
      if (keys.length > 1)
        ExpansionTile(
          dense: true,
          tilePadding: const EdgeInsetsDirectional.only(start: 16, end: 12),
          title: Text(t.syncSourceDetails, style: theme.textTheme.labelMedium),
          childrenPadding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 10),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final key in keys.skip(1))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: comparison(key),
              ),
          ],
        ),
    ]);
  }
}

String _field(L10n t, String key) {
  if (key.startsWith(aiDefaultModelPrefix)) {
    final id = key.substring(aiDefaultModelPrefix.length);
    final row = Prefs()
        .getAiProviders()
        .whereType<Map>()
        .where((entry) => entry['id'] == id)
        .firstOrNull;
    final title = row?['title'];
    if (title is String && title.isNotEmpty) return title;
    return id.length > 12 ? '…${id.substring(id.length - 8)}' : id;
  }
  if (key.startsWith('aiEffort_')) return t.syncSourceReasoning;
  return switch (key) {
    'themeMode' => t.settingsAppearanceTheme,
    'themeColor' => t.settingsAppearanceThemeColor,
    'pageTurnStyle' => t.pageTurningStyle,
    'pageCurlEnabled' => t.pageTurnCurl,
    'pageTurningType' => t.readingPagePageTurningMethod,
    'font' => t.font,
    'locale' => t.settingsAppearanceLanguage,
    'translateService' => t.underlineTranslation,
    'fullTextTranslateService' => t.fullTextTranslation,
    'translateFrom' => t.syncSourceFrom,
    'translateTo' => t.syncSourceTo,
    'aiReadingPersona' => t.aiPersonaLabel,
    'aiCustomSystemPrompt' => t.aiCustomSystemPrompt,
    'userPrompts' => t.settingsAiUserPrompts,
    'aiRoute_chat' => t.aiChat,
    'aiRoute_inline' => t.aiSceneThought,
    'aiRoute_title' => t.aiTitleScene,
    'aiRoute_translate' ||
    'aiTranslateProviderId' ||
    'aiTranslateServiceId' =>
      t.aiSceneTranslateProvider,
    'aiRoute_ocr' ||
    'aiVisionProviderId' ||
    'aiVisionServiceId' =>
      t.aiSceneOcr,
    'selectedAiService' => t.aiSceneRoutingTitle,
    'ttsService' => t.settingsNarrateTtsService,
    'ttsRate' => t.ttsRate,
    'ttsPitch' => t.ttsPitch,
    'textAlignment' => t.textAlignment,
    'writingMode' => t.readingPageWritingDirection,
    'readTheme' => t.readingPageTheme,
    'readStyle' || 'bookStyle' => t.readingPageStyle,
    'readingInfo' => t.readingPageReadingInfo,
    'bgimg' => t.readingPageStyleBackground,
    'trueDarkMode' => t.syncSourceDark,
    'eInkMode' => t.eInkMode,
    'useBookStyles' => t.useBookStyles,
    'customCSS' || 'customCSSEnabled' => t.customCssEnabled,
    'bgimgFit' => t.readingPageStyleBgimgFit,
    'hideStatusBar' => t.syncSourceStatusBar,
    'bookshelfListView' => t.syncSourceView,
    'openBookAnimation' => t.settingsAppearanceOpenBookAnimation,
    'autoAdjustReadingTheme' => t.readingPageAutoAdjustReadingTheme,
    'awakeTime' => t.readingPageScreenTimeout,
    'annotationType' => t.notesFilterAnnotations,
    'annotationColor' => t.readingPageShareColor,
    _ => t.settingsAiPrompt,
  };
}

// Never stringify an entire backup entry. Even a non-secret group can
// contain private text, local file paths or an obsolete embedded config.
String _describe(
    BuildContext context, Map<String, dynamic> values, String key) {
  final t = L10n.of(context);
  final entry = values[key];
  if (entry is! Map) return t.settingsAiProviderDefault;
  final raw = entry['value'];
  if (raw == null) return t.syncSourceMissing;
  if (raw == '') {
    if (key.startsWith('aiRoute_')) return t.aiSceneGlobal;
    if (key.startsWith('aiEffort_')) {
      return t.settingsAiProviderReasoningEffortAuto;
    }
    return t.syncSourceReset;
  }
  if (raw is bool) return raw ? t.syncSourceOn : t.codeHighlightOff;
  if (key == 'themeColor' && raw is int) {
    return ReaderPalette.fromSeed(Color(raw))?.label(t) ??
        '#${raw.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}';
  }
  if (raw is num) return '$raw';
  if (raw is! String ||
      key.startsWith('aiPrompt') ||
      key == 'aiQuickPrompts' ||
      key == 'aiCustomSystemPrompt' ||
      key == 'userPrompts' ||
      key == 'customCSS') {
    return t.syncSourcePrivate;
  }
  if (raw.startsWith('{') || raw.startsWith('[')) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return t.syncSourcePrivate;
      if (key == 'font' && json['label'] is String) {
        return switch (json['label']) {
          'book' => t.followBook,
          'system' => t.systemFont,
          _ => json['label'] as String,
        };
      }
      if (key == 'readTheme') {
        final paper = ReaderPalette.values
            .where((p) => p.name == json['paper'])
            .firstOrNull;
        return paper?.label(t) ?? t.uiCustom;
      }
      if (key == 'bookStyle' || key == 'readStyle') {
        final parts = [
          for (final (field, label) in [
            ('fontSize', t.readingPageFontSize),
            ('lineHeight', t.readingPageLineSpacing),
            ('sideMargin', t.readingPageSideMargin),
          ])
            if (num.tryParse('${json[field]}') != null) '$label ${json[field]}',
        ];
        if (parts.isNotEmpty) return parts.join(' · ');
      }
      if (key.startsWith('aiRoute_') && json['model'] is String) {
        return json['model'];
      }
    } on FormatException {
      return t.syncSourceNoValues;
    }
    return t.syncSourcePrivate;
  }
  final localized = switch ((key, raw)) {
    ('pageTurnMode', 'simple') => t.pageTurnModeSimple,
    ('pageTurnMode', 'custom') => t.pageTurnModeCustom,
    ('notesLayout', 'cards') => t.notesCard,
    ('notesLayout', 'journal') => t.notesJournal,
    ('notesLayout', 'compact') => t.notesCompact,
    ('comicDefaultMode', 'ltr') => t.comicReadLtr,
    ('comicDefaultMode', 'rtl') => t.comicReadRtl,
    ('comicDefaultMode', 'strip') => t.comicReadStrip,
    ('comicDefaultLayout', 'single') => t.comicSinglePage,
    ('comicDefaultLayout', 'split') => t.comicSplitSpreads,
    ('comicDefaultLayout', 'pair') => t.comicPairedPages,
    ('sortField', _) => SortFieldEnum.values
        .where((e) => e.name == raw)
        .firstOrNull
        ?.getL10n(context),
    ('sortOrder', _) => SortOrderEnum.values
        .where((e) => e.name == raw)
        .firstOrNull
        ?.getL10n(context),
    _ => null
  };
  if (localized != null) return localized;
  if (key == 'translateService' || key == 'fullTextTranslateService') {
    if (raw == 'microsoft' ||
        TranslateService.values.any((s) => s.name == raw)) {
      return getTranslateService(raw).getLabel(context);
    }
    return t.syncSourceNoValues;
  }
  if (key == 'locale' ||
      key == 'translateFrom' ||
      key == 'translateTo' ||
      key == 'fullTextTranslateFrom' ||
      key == 'fullTextTranslateTo') {
    if (raw.toLowerCase() == 'system') return t.settingsLanguageFollowSystem;
    return LangListEnum.values
            .where((v) => v.code.toLowerCase() == raw.toLowerCase())
            .firstOrNull
            ?.getNative(context) ??
        raw;
  }
  if (key == 'pageTurnStyle') {
    final curl = values['pageCurlEnabled'];
    if (raw == 'curl' ||
        (raw == 'slide' && curl is Map && curl['value'] == true)) {
      final eink = values['eInkMode'];
      return eink is Map && eink['value'] == true
          ? t.noAnimation
          : t.pageTurnCurl;
    }
    return switch (raw) {
      'slide' => t.slide,
      'scroll' => t.scroll,
      'noAnimation' => t.noAnimation,
      _ => t.syncSourceNoValues,
    };
  }
  if (key == 'themeMode') {
    return switch (raw) {
      'dark' => t.settingsDarkMode,
      'light' => t.settingsLightMode,
      _ => t.settingsLanguageFollowSystem,
    };
  }
  if (key.startsWith('aiEffort_')) {
    return switch (raw) {
      'high' => t.settingsAiProviderReasoningEffortHigh,
      'medium' => t.settingsAiProviderReasoningEffortMedium,
      'low' => t.settingsAiProviderReasoningEffortLow,
      _ => t.settingsAiProviderReasoningEffortAuto,
    };
  }
  if (key == 'ttsService') {
    return switch (raw) {
      'system' => t.settingsNarrateSystemTts,
      'aliyun' => t.settingsNarrateAliyunTts,
      'azure' => t.settingsNarrateAzureTts,
      'openai' => t.settingsNarrateOpenAiTts,
      _ => t.syncSourceNoValues,
    };
  }
  if (key == 'bgimg' || key == 'font' || key == 'readingInfo') {
    return t.syncSourcePrivate;
  }
  return raw;
}
