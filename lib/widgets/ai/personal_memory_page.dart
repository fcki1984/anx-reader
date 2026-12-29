import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

Future<void> editPersonalMemory(BuildContext context,
    {PersonalMemory? entry,
    String? initial,
    String? source,
    List<PersonalMemory>? merge}) async {
  final l = L10n.of(context);
  var text =
      entry?.text ?? initial ?? merge?.map((e) => e.text).join('\n') ?? '';
  var labels = entry?.tags.join(', ') ??
      merge?.expand((e) => e.tags).toSet().join(', ') ??
      '';
  var enabled = entry?.enabled ?? merge?.every((e) => e.enabled) ?? true;
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
                  scrollable: true,
                  title: Text(
                      merge == null ? l.aiPersonalMemory : l.aiMemoryMerge),
                  content: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(l.aiMemoryHelp),
                    TextFormField(
                        initialValue: text,
                        maxLines: 5,
                        minLines: 2,
                        maxLength: 500,
                        onChanged: (v) => update(() => text = v)),
                    TextFormField(
                        initialValue: labels,
                        decoration:
                            InputDecoration(labelText: l.aiMemoryLabels),
                        onChanged: (v) => labels = v),
                    SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(l.aiMemoryEnabled),
                        value: enabled,
                        onChanged: (v) => update(() => enabled = v)),
                  ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: Text(l.commonCancel)),
                    FilledButton(
                        onPressed: text.trim().isEmpty || text.length > 500
                            ? null
                            : () => Navigator.pop(ctx, true),
                        child: Text(l.commonSave))
                  ])));
  if (confirmed != true) return;
  try {
    final tags = labels
        .split(RegExp('[,，]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    if (merge != null) {
      await PersonalMemory.merge(merge, text, tags: tags, enabled: enabled);
    } else {
      entry?.checkCurrent();
      await (entry?.copyWith(text: text, tags: tags, enabled: enabled) ??
              PersonalMemory(
                  PersonalMemory.newId(), text.trim(), tags, enabled, source))
          .save();
    }
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.commonFailed)));
    }
  }
}

class PersonalMemoryPage extends StatefulWidget {
  const PersonalMemoryPage({super.key, this.usedIds});
  final Set<String>? usedIds;
  @override
  State<PersonalMemoryPage> createState() => _PersonalMemoryPageState();
}

class _PersonalMemoryPageState extends State<PersonalMemoryPage> {
  final _selected = <String>{};
  String _query = '';
  bool? _enabled;

  Future<void> _apply(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(_selected.clear);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).commonFailed)));
      }
    }
  }

  Future<void> _confirm(List<PersonalMemory> items, {bool undo = false}) async {
    final l = L10n.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(undo ? l.aiMemoryUnmerge : l.aiMemoryForget),
        content: Text([
          undo ? l.aiMemoryUndoHint : l.aiMemoryForgetMany,
          for (final m in undo ? items.single.originals : items) m.text,
        ].join('\n\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l.commonCancel)),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l.commonConfirm)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _apply(() async {
      if (undo) return items.single.undoMerge();
      for (final m in items) {
        m.checkCurrent();
        await m.forget();
      }
    });
  }

  Future<void> _enable(List<PersonalMemory> items, bool enabled) =>
      _apply(() async {
        for (final m in items) {
          m.checkCurrent();
          await m.copyWith(enabled: enabled).save();
        }
      });

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
      valueListenable: PersonalMemory.changes,
      builder: (context, _, __) => _buildPage(context));

  Widget _buildPage(BuildContext context) {
    final l = L10n.of(context);
    final used = widget.usedIds;
    final memories = PersonalMemory.all()
        .where((m) => used == null || used.contains(m.id))
        .where((m) => _enabled == null || m.enabled == _enabled)
        .where((m) => [
              m.text,
              ...m.tags,
              m.source ?? '',
              if (m.automatic) l.aiMemoryAutomatic
            ].any((v) => v.toLowerCase().contains(_query)))
        .toList();
    final selected = memories.where((m) => _selected.contains(m.id)).toList();
    void toggle(PersonalMemory m) => setState(() {
          if (!_selected.add(m.id)) _selected.remove(m.id);
        });
    final selecting = selected.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        leading: selecting
            ? IconButton(
                icon: const Icon(Icons.close),
                tooltip: l.commonCancel,
                onPressed: () => setState(_selected.clear))
            : null,
        title: Text(selecting
            ? '${selected.length}'
            : used == null
                ? l.aiPersonalMemory
                : l.aiUsedMemory),
        actions: [
          if (selecting) ...[
            IconButton(
                icon: const Icon(Icons.select_all),
                tooltip: l.aiMemorySelectAll,
                onPressed: () => setState(
                    () => _selected.addAll(memories.map((m) => m.id)))),
            IconButton(
                icon: const Icon(Icons.merge),
                tooltip: l.aiMemoryMerge,
                onPressed: selected.length < 2
                    ? null
                    : () => _apply(
                        () => editPersonalMemory(context, merge: selected))),
            IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: l.aiMemoryForget,
                onPressed: () => _confirm(selected)),
          ] else if (used == null)
            IconButton(
                icon: const Icon(Icons.add),
                tooltip: l.aiRemember,
                onPressed: () => editPersonalMemory(context)),
        ],
      ),
      bottomNavigationBar: !selecting
          ? null
          : SafeArea(
              child: Wrap(alignment: WrapAlignment.center, children: [
                TextButton.icon(
                    icon: const Icon(Icons.play_arrow),
                    label: Text(l.aiMemoryEnabled),
                    onPressed: () => _enable(selected, true)),
                TextButton.icon(
                    icon: const Icon(Icons.pause),
                    label: Text(l.readerMemoryPause),
                    onPressed: () => _enable(selected, false)),
              ]),
            ),
      body: ListView(children: [
        if (used == null) ...[
          _backgroundSettings(context),
          Padding(
              padding: const EdgeInsets.all(16), child: Text(l.aiMemoryHelp)),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: l.aiMemorySearch),
                onChanged: (value) => setState(() {
                  _query = value.trim().toLowerCase();
                  _selected.clear();
                }),
              )),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Wrap(spacing: 8, children: [
                for (final filter in <bool?>[null, true, false])
                  ChoiceChip(
                      label: Text(filter == null
                          ? l.notesFilterAll
                          : filter
                              ? l.aiMemoryEnabled
                              : l.aiMemoryPaused),
                      selected: _enabled == filter,
                      onSelected: (_) => setState(() {
                            _enabled = filter;
                            _selected.clear();
                          })),
              ])),
        ],
        if (used != null && memories.isEmpty)
          Padding(
              padding: const EdgeInsets.all(16),
              child: Text(l.aiUsedMemoryGone)),
        for (final m in memories)
          ListTile(
            key: ValueKey(m.id),
            leading: Checkbox(
                value: _selected.contains(m.id), onChanged: (_) => toggle(m)),
            title: Text(m.text),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text([
                  if (!m.enabled) l.aiMemoryPaused,
                  if (m.automatic) l.aiMemoryAutomatic,
                  DateFormat.yMd().format(
                      DateTime.fromMicrosecondsSinceEpoch(int.parse(m.id))),
                  ...m.tags,
                  if (m.source != null) m.source!,
                ].join(' · ')),
                if (used != null && !selecting)
                  Wrap(children: [
                    TextButton(
                      onPressed: () => editPersonalMemory(context, entry: m),
                      child: Text(l.commonEdit),
                    ),
                    TextButton(
                      onPressed: () => _enable([m], !m.enabled),
                      child: Text(
                          m.enabled ? l.readerMemoryPause : l.aiMemoryEnabled),
                    ),
                  ]),
              ],
            ),
            onTap: () =>
                selecting ? toggle(m) : editPersonalMemory(context, entry: m),
            onLongPress: () => toggle(m),
            trailing: selecting
                ? null
                : PopupMenuButton<String>(
                    itemBuilder: (_) => [
                      if (used == null)
                        PopupMenuItem(
                            value: 'enable',
                            child: Text(m.enabled
                                ? l.readerMemoryPause
                                : l.aiMemoryEnabled)),
                      if (m.originals.isNotEmpty)
                        PopupMenuItem(
                            value: 'undo', child: Text(l.aiMemoryUnmerge)),
                      PopupMenuItem(
                          value: 'delete', child: Text(l.aiMemoryForget)),
                    ],
                    onSelected: (action) {
                      switch (action) {
                        case 'enable':
                          _enable([m], !m.enabled);
                        case 'undo':
                          _confirm([m], undo: true);
                        case 'delete':
                          _confirm([m]);
                      }
                    },
                  ),
          ),
      ]),
    );
  }

  Future<void> _choose(BuildContext context) async {
    final l = L10n.of(context);
    final scope = CloudAi.scope;
    if (cloudTaskManaged('memory')) return;
    final providers = loadAiProviders();
    final choices = {
      for (final p in providers)
        if (p.enabled && CloudAi.available(p) && p.url.trim().isNotEmpty)
          for (final model in p.availableModels)
            AiRoute(providerId: p.id, model: model):
                aiModelLabel(providers, p, model),
    };
    final route = await showDialog<AiRoute>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(l.aiMemoryModel),
        children: [
          if (choices.isEmpty)
            Padding(
                padding: const EdgeInsets.all(16),
                child: Text(l.aiSceneNoModels)),
          for (final option in choices.entries)
            ListTile(
                title: Text(option.value),
                selected: option.key == MemoryBackground.route,
                onTap: () => Navigator.pop(ctx, option.key)),
        ],
      ),
    );
    if (route == null ||
        scope != CloudAi.scope ||
        (route == MemoryBackground.route && MemoryBackground.target != null)) {
      return;
    }
    await MemoryBackground.configure(route, enabled: false);
  }

  Future<void> _editRules(BuildContext context) async {
    final l = L10n.of(context);
    final defaults = l.aiMemoryRulesDefault;
    var rules = MemoryBackground.customRules ?? defaults;
    var revision = 0;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          scrollable: true,
          title: Text(l.aiMemoryRules),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                key: ValueKey(revision),
                initialValue: rules,
                minLines: 4,
                maxLines: 8,
                maxLength: 1000,
                decoration: const InputDecoration(border: OutlineInputBorder()),
                onChanged: (v) => update(() => rules = v),
              ),
              Text(l.aiMemoryRulesHint,
                  style: Theme.of(ctx).textTheme.bodySmall),
              TextButton(
                onPressed: rules == defaults
                    ? null
                    : () => update(() {
                          rules = defaults;
                          revision++;
                        }),
                child: Text(l.cssRestoreDefault),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l.commonCancel)),
            FilledButton(
              onPressed: rules.trim().isEmpty
                  ? null
                  : () => Navigator.pop(ctx, rules.trim()),
              child: Text(l.commonSave),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    final custom = result == defaults ? '' : result;
    if (custom != (MemoryBackground.customRules ?? '')) {
      await _apply(() => MemoryBackground.setRules(custom));
    }
  }

  Widget _backgroundSettings(BuildContext context) {
    final l = L10n.of(context);
    final target = MemoryBackground.target;
    final route = MemoryBackground.route;
    final label = target == null
        ? null
        : aiModelLabel(loadAiProviders(), target, target.model);
    final usage = MemoryBackground.usage;
    final shared = cloudTaskManaged('memory');
    return ExpansionTile(
      leading: const Icon(Icons.auto_awesome_outlined),
      title: Text(l.aiMemoryAutomatic),
      subtitle: Text(route == null
          ? l.aiMemoryNotConfigured
          : target == null
              ? l.aiSessionModelUnavailable
              : '$label · ${MemoryBackground.enabled ? l.settingsAiProviderEnabled : l.aiMemoryPaused}'),
      children: [
        ListTile(
            title: Text(l.aiMemoryModel),
            subtitle: Text([
              if (shared) l.aiCloudTaskDefault,
              if (target == null) l.aiMemoryNotConfigured else label!,
              if (shared && target == null) l.cloudServicesManaged,
            ].join(' · ')),
            trailing: shared ? null : const Icon(Icons.chevron_right),
            onTap: shared ? null : () => _choose(context)),
        if (!shared &&
            target != null &&
            supportsScenarioEffort(AiScenario.chat, target, target.model))
          ListTile(
              title: Text(l.settingsAiProviderReasoningEffort),
              trailing: DropdownButton<AiReasoningEffort>(
                value: MemoryBackground.effort,
                items: [
                  for (final e in AiReasoningEffort.values)
                    DropdownMenuItem(
                        value: e,
                        child: Text(switch (e) {
                          AiReasoningEffort.auto =>
                            l.settingsAiProviderReasoningEffortAuto,
                          AiReasoningEffort.low =>
                            l.settingsAiProviderReasoningEffortLow,
                          AiReasoningEffort.medium =>
                            l.settingsAiProviderReasoningEffortMedium,
                          AiReasoningEffort.high =>
                            l.settingsAiProviderReasoningEffortHigh,
                        })),
                ],
                onChanged: (v) {
                  if (v != null) {
                    MemoryBackground.configure(route,
                        enabled: MemoryBackground.enabled, effort: v);
                  }
                },
              )),
        ListTile(
          title: Text(l.aiMemoryRules),
          subtitle: Text(MemoryBackground.customRules ?? l.aiMemoryRulesDefault,
              maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.edit_outlined),
          onTap: () => _editRules(context),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(l.aiMemoryAutomaticHint),
        ),
        SwitchListTile(
          title: Text(l.aiMemoryAutomatic),
          value: MemoryBackground.enabled,
          onChanged: target == null && !MemoryBackground.enabled
              ? null
              : (v) => MemoryBackground.configure(route,
                  enabled: v, effort: MemoryBackground.effort),
        ),
        if (MemoryBackground.lastCheck case final check?)
          ListTile(
            title: Text(l.aiMemoryLastCheck),
            subtitle: Text([
              DateFormat.yMd().add_jm().format(check.time),
              switch (check.result) {
                MemoryCheckResult.saved => l.aiMemorySavedNew,
                MemoryCheckResult.noNew => l.aiMemoryNoNew,
                MemoryCheckResult.skippedInput => l.aiMemorySkippedInput,
                MemoryCheckResult.skippedDuplicate =>
                  l.aiMemorySkippedDuplicate,
                MemoryCheckResult.skippedModel => l.aiMemorySkippedModel,
                MemoryCheckResult.stopped => l.aiMemoryStopped,
                MemoryCheckResult.failed =>
                  check.failure?.label(l) ?? l.aiMemoryFailed,
                MemoryCheckResult.invalidResult => l.aiMemoryInvalidResult,
              },
            ].join(' · ')),
          ),
        ListTile(
            title: Text(l.aiMemoryUsage),
            subtitle: Text([
              '${l.aiMemoryCalls} ${MemoryBackground.calls}',
              '${l.aiReplyInput} ${usage.inputTokens ?? l.aiReplyUsageUnavailable}',
              '${l.aiReplyOutput} ${usage.outputTokens ?? l.aiReplyUsageUnavailable}',
              if (usage.cacheReadTokens != null)
                '${l.aiReplyCacheHit} ${usage.cacheReadTokens}',
            ].join(' · '))),
      ],
    );
  }
}
