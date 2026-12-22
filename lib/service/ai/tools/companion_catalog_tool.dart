import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/base_tool.dart';
import 'package:flutter/material.dart';

final companionCatalogToolDefinition = AiToolDefinition(
  id: CompanionCatalogTool.id,
  displayNameBuilder: (l) => l.catalogTool,
  descriptionBuilder: (l) => l.catalogToolHint,
  agentDescription:
      'Propose a custom role or skill change only at the reader’s explicit request. Wait for confirmation.',
  build: (context) => CompanionCatalogTool(
    (skill, original, draft) => confirmCatalogChange(context.ref.context,
        skill: skill, original: original, draft: draft),
    authorized: () => context.permits(CompanionCatalogTool.id),
  ).tool,
);

/// Only a proposal crosses the tool boundary. Prior versions and the original
/// item are displayed locally, never returned as tool observations.
class CompanionCatalogTool extends RepositoryTool<JsonMap, JsonMap> {
  CompanionCatalogTool(this.confirm, {this.authorized})
      : super(
          name: id,
          description:
              'Only when explicitly asked to create, edit or delete a custom reading skill or role. '
              'Use the exact original name for edits and deletion. Ask if unknown. '
              'Supply full replacement instructions for create/edit. Roles set the companion’s voice. '
              'Skills describe when to use or skip a method, evidence, steps and checks. '
              'The reader reviews the proposal. Never retry a declined proposal.',
          inputJsonSchema: const {
            'type': 'object',
            'properties': {
              'kind': {
                'type': 'string',
                'enum': ['role', 'skill']
              },
              'action': {
                'type': 'string',
                'enum': ['create', 'edit', 'delete']
              },
              'name': {'type': 'string'},
              'newName': {
                'type': 'string',
                'description': 'Optional new name on edit.'
              },
              'instructions': {
                'type': 'string',
                'description': 'Required for create and edit. Omit for delete.'
              },
            },
            'required': ['kind', 'action', 'name'],
            'additionalProperties': false,
          },
        );

  static const id = 'companion_catalog';
  final bool Function()? authorized;
  bool get allowed => authorized?.call() ?? Prefs().isAiToolEnabled(id);
  final Future<bool> Function(bool, CatalogItem?, CatalogDraft?) confirm;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<JsonMap> run(JsonMap input) async {
    if (!allowed) throw StateError('Tool disabled');
    final action = input['action'];
    final name = input['name'];
    final kind = input['kind'];
    if (!const {'role', 'skill'}.contains(kind) ||
        !const {'create', 'edit', 'delete'}.contains(action) ||
        name is! String ||
        name.trim().isEmpty ||
        input.keys.any((key) => !{
              'kind',
              'action',
              'name',
              if (action == 'edit') 'newName',
              if (action != 'delete') 'instructions'
            }.contains(key))) {
      throw const FormatException('Invalid catalog change');
    }
    final skill = kind == 'skill';
    final items = CompanionCatalog.items(skill: skill);
    final original = items.where((e) => e.name == name.trim()).firstOrNull;
    if ((action == 'create') != (original == null)) {
      throw StateError('Check the exact custom item name');
    }
    final draft = action == 'delete'
        ? null
        : CompanionCatalog.draft(
            input['newName'] ?? name, input['instructions']);
    if (items.any((e) => e.id != original?.id && e.name == draft?.name)) {
      throw const FormatException('Duplicate name');
    }
    if (!await confirm(skill, original, draft) || !allowed) {
      return {
        'applied': false,
        'reason': 'Declined or unavailable. Do not retry.'
      };
    }
    if (draft == null) {
      await CompanionCatalog.delete(original!);
    } else {
      await CompanionCatalog.save(
          skill: skill, draft: draft, original: original);
    }
    return {'applied': true, 'action': action};
  }
}

Future<bool> confirmCatalogChange(BuildContext context,
    {required bool skill, CatalogItem? original, CatalogDraft? draft}) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) {
    return false;
  }
  final l = L10n.of(context);
  final title = draft == null
      ? l.catalogDelete
      : original == null
          ? (skill ? l.catalogAddSkill : l.catalogAddRole)
          : l.catalogPreview;
  final accepted = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(skill ? l.aiSkills : l.aiPersonaLabel,
              style: Theme.of(ctx).textTheme.labelLarge),
          if (original != null) ...[
            if (draft != null) Text(l.catalogOriginal),
            Text(original.name, style: Theme.of(ctx).textTheme.titleMedium),
            Text(original.body),
          ],
          if (draft != null) ...[
            if (original != null) ...[const Divider(), Text(l.catalogPreview)],
            Text(draft.name, style: Theme.of(ctx).textTheme.titleMedium),
            Text(draft.body),
          ]
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l.commonCancel)),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(draft == null ? l.commonDelete : l.commonSave)),
      ],
    ),
  );
  return accepted == true && context.mounted;
}
