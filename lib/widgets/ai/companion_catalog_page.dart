import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/tools/companion_catalog_tool.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:flutter/material.dart';

class CompanionCatalogPage extends StatefulWidget {
  const CompanionCatalogPage({super.key, required this.skills});

  final bool skills;

  @override
  State<CompanionCatalogPage> createState() => _CompanionCatalogPageState();
}

class _CompanionCatalogPageState extends State<CompanionCatalogPage> {
  Future<void> _edit([CatalogItem? original]) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) =>
            _CatalogEditor(skill: widget.skills, original: original)));
    if (mounted) setState(() {});
  }

  Future<void> _apply(Future<void> action, {bool close = false}) async {
    try {
      await action;
      if (mounted && close) Navigator.maybePop(context);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).commonFailed)));
      }
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final skills = widget.skills;
    final selected = CompanionCatalog.selectedRole;
    final items = CompanionCatalog.items(skill: skills);
    return Scaffold(
      appBar: AppBar(
        title: Text(skills ? l.aiSkills : l.aiPersonaLabel),
        actions: [
          IconButton(
              onPressed: _edit,
              icon: const Icon(Icons.add),
              tooltip: skills ? l.catalogAddSkill : l.catalogAddRole),
        ],
      ),
      body: ListView(
        children: [
          Padding(
              padding: const EdgeInsets.all(16),
              child: Text(skills ? l.catalogLocal : l.catalogRoleHelp)),
          for (final item in items)
            ListTile(
              title: Text(item.name),
              subtitle:
                  Text(item.body, maxLines: 2, overflow: TextOverflow.ellipsis),
              selected: item.id == selected?.id,
              leading: skills
                  ? Switch(
                      value: item.enabled,
                      onChanged: (v) => _apply(item.setEnabled(v)))
                  : Icon(item.id == selected?.id
                      ? Icons.check_circle
                      : Icons.person_outline),
              trailing: IconButton(
                  tooltip: l.commonEdit,
                  onPressed: () => _edit(item),
                  icon: const Icon(Icons.edit_outlined)),
              onTap: skills
                  ? () => _edit(item)
                  : () =>
                      _apply(CompanionCatalog.selectRole(item), close: true),
            ),
          if (items.isNotEmpty) const Divider(),
          if (skills)
            for (final skill in ReadingSkill.values)
              ListTile(
                leading: const Icon(Icons.auto_stories_outlined),
                title: Text(skill.label(l)),
                subtitle: Text(skill.hint(l)),
              )
          else
            for (final preset in AiReadingPersona.values)
              ListTile(
                leading: Icon(preset.icon),
                selected:
                    selected == null && preset == Prefs().aiReadingPersona,
                title: Text(preset.label(l)),
                trailing: selected == null && preset == Prefs().aiReadingPersona
                    ? const Icon(Icons.check_circle)
                    : null,
                onTap: () =>
                    _apply(CompanionCatalog.selectPreset(preset), close: true),
              ),
        ],
      ),
    );
  }
}

class _CatalogEditor extends StatefulWidget {
  const _CatalogEditor({required this.skill, required this.original});

  final bool skill;
  final CatalogItem? original;

  @override
  State<_CatalogEditor> createState() => _CatalogEditorState();
}

class _CatalogEditorState extends State<_CatalogEditor> {
  late final _name = TextEditingController(text: widget.original?.name);
  late final _body = TextEditingController(text: widget.original?.body);
  late bool _enabled = widget.original?.enabled ?? true;
  bool _busy = false;
  late final _assistant = CatalogAssistant(() => mounted);

  @override
  void dispose() {
    _assistant.cancel();
    _name.dispose();
    _body.dispose();
    super.dispose();
  }

  void _error(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _commit({bool delete = false}) async {
    final l = L10n.of(context);
    final original = widget.original;
    if (delete &&
        !await confirmCatalogChange(context,
            skill: widget.skill, original: original)) {
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      if (delete) {
        await CompanionCatalog.delete(original!);
      } else {
        await CompanionCatalog.save(
            skill: widget.skill,
            original: original,
            enabled: _enabled,
            draft: CompanionCatalog.draft(_name.text, _body.text));
      }
      if (mounted) Navigator.pop(context);
    } on ArgumentError {
      _error(l.catalogDuplicate);
    } catch (_) {
      _error(l.commonFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _replace(CatalogDraft draft) => setState(() {
        _name.text = draft.name;
        _body.text = draft.body;
      });

  Future<void> _ask({bool trial = false}) async {
    final l = L10n.of(context);
    final title = trial ? l.catalogTrial : l.catalogDraft;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final consent = EnvVar.isAppStore &&
        Prefs().shouldShowHint(HintKey.aiDataSharingConsent);
    String request = '';
    final send = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(trial ? l.catalogTrialHint : l.catalogDraftHint),
              if (consent) Text(l.aiDataSharingContent),
              TextFormField(
                autofocus: true,
                minLines: 3,
                maxLines: 8,
                decoration: InputDecoration(
                    hintText: trial ? l.catalogSample : l.catalogRequest),
                onChanged: (v) => update(() => request = v.trim()),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed:
                    request.isEmpty ? null : () => Navigator.pop(ctx, true),
                child: Text(consent ? l.aiDataSharingAgree : title)),
          ],
        ),
      ),
    );
    if (send != true || !mounted) return;
    if (consent) Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    setState(() => _busy = true);
    try {
      if (trial) {
        final answer = await _assistant.trySkill(
            locale: locale, method: _body.text, sample: request);
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: Text(title),
            content: SelectableText(answer),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(MaterialLocalizations.of(ctx).closeButtonLabel))
            ],
          ),
        );
      } else {
        final generated = await _assistant.generate(
            locale: locale,
            skill: widget.skill,
            request: request,
            current: (name: _name.text, body: _body.text));
        if (mounted) _replace(generated);
      }
    } catch (_) {
      _error(l.catalogTryAgain);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final original = widget.original;
    final bodyReady = !_busy && _body.text.trim().isNotEmpty;
    final title = original == null
        ? (widget.skill ? l.catalogAddSkill : l.catalogAddRole)
        : original.name;
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          if (original != null)
            IconButton(
                tooltip: l.commonDelete,
                icon: const Icon(Icons.delete_outline),
                onPressed: _busy ? null : () => _commit(delete: true)),
          TextButton(
            onPressed:
                bodyReady && _name.text.trim().isNotEmpty ? _commit : null,
            child: Text(l.commonSave),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Wrap(spacing: 8, children: [
            OutlinedButton.icon(
                onPressed: _busy ? null : _ask,
                icon: const Icon(Icons.auto_awesome_outlined),
                label: Text(l.catalogDraft)),
            if (widget.skill)
              OutlinedButton.icon(
                  onPressed: bodyReady ? () => _ask(trial: true) : null,
                  icon: const Icon(Icons.play_arrow_outlined),
                  label: Text(l.catalogTrial)),
            if (original?.previous case final previous?)
              TextButton.icon(
                  onPressed: _busy ? null : () => _replace(previous),
                  icon: const Icon(Icons.restore),
                  label: Text(l.catalogRestore)),
          ]),
          if (_busy) const LinearProgressIndicator(),
          TextField(
              controller: _name,
              enabled: !_busy,
              maxLength: 80,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(labelText: l.catalogName)),
          TextField(
              controller: _body,
              enabled: !_busy,
              maxLength: 8000,
              minLines: 6,
              maxLines: null,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText:
                    widget.skill ? l.catalogSkillBody : l.catalogRoleBody,
                hintText: widget.skill ? l.catalogSkillHint : null,
                hintMaxLines: 5,
                alignLabelWithHint: true,
                border: const OutlineInputBorder(),
              )),
          if (widget.skill)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.aiMemoryEnabled),
              value: _enabled,
              onChanged: _busy ? null : (v) => setState(() => _enabled = v),
            ),
        ],
      ),
    );
  }
}
