import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

Future<void> editPersonalMemory(BuildContext context,
    {PersonalMemory? entry, String? initial, String? source}) async {
  final l = L10n.of(context);
  var text = entry?.text ?? initial ?? '';
  var labels = entry?.tags.join(', ') ?? '';
  var enabled = entry?.enabled ?? true;
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
                  scrollable: true,
                  title: Text(l.aiPersonalMemory),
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
    await PersonalMemory(
            entry?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
            text.trim(),
            labels
                .split(RegExp('[,，]'))
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toSet()
                .toList(),
            enabled,
            entry?.source ?? source)
        .save();
  } catch (_) {
    if (context.mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.commonFailed)));
  }
}

class PersonalMemoryPage extends StatefulWidget {
  const PersonalMemoryPage({super.key});
  @override
  State<PersonalMemoryPage> createState() => _PersonalMemoryPageState();
}

class _PersonalMemoryPageState extends State<PersonalMemoryPage> {
  Future<void> edit([PersonalMemory? entry]) async {
    await editPersonalMemory(context, entry: entry);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(l.aiPersonalMemory), actions: [
          IconButton(
              icon: const Icon(Icons.add),
              tooltip: l.aiRemember,
              onPressed: () => edit())
        ]),
        body: ListView(children: [
          Padding(
              padding: const EdgeInsets.all(16), child: Text(l.aiMemoryHelp)),
          for (final m in PersonalMemory.all())
            ListTile(
                leading: Icon(m.enabled
                    ? Icons.lightbulb_outline
                    : Icons.pause_circle_outline),
                title: Text(m.text),
                subtitle: Text([
                  DateFormat.yMd().format(
                      DateTime.fromMicrosecondsSinceEpoch(int.parse(m.id))),
                  ...m.tags,
                  if (m.source != null) m.source!
                ].join(' · ')),
                onTap: () => edit(m),
                trailing: IconButton(
                    tooltip: l.aiMemoryForget,
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () async {
                      final ok = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                                  content: Text(l.aiMemoryForgetHint),
                                  actions: [
                                    TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, false),
                                        child: Text(l.commonCancel)),
                                    TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, true),
                                        child: Text(l.aiMemoryForget))
                                  ]));
                      if (ok != true) return;
                      await m.forget();
                      if (mounted) setState(() {});
                    }))
        ]));
  }
}
