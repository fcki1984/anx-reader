import 'dart:convert';

import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/widgets/ai/companion_catalog_page.dart';
import 'package:anx_reader/widgets/ai/compaction_settings.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/widgets/ai/personal_memory_page.dart';
import 'package:anx_reader/page/settings_page/subpage/ai_chat_page.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/widgets/ai/cloud_model_choices.dart';
import 'package:anx_reader/widgets/ai/session_tool_dialog.dart';
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/utils/toast/common.dart';

class AISettings extends ConsumerStatefulWidget {
  const AISettings({super.key});

  @override
  ConsumerState<AISettings> createState() => _AISettingsState();
}

class _AISettingsState extends ConsumerState<AISettings> {
  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);

    final toolDefs = AiToolRegistry.definitions;
    final enabledToolIds = Prefs().enabledAiToolIds;

    final toolsTile = CustomSettingsTile(
      child: Column(
        children: [
          for (final tool in toolDefs)
            SettingsTile.switchTile(
              initialValue: enabledToolIds.contains(tool.id),
              onToggle: (value) {
                final next = Set<String>.from(enabledToolIds);
                if (value) {
                  next.add(tool.id);
                } else {
                  next.remove(tool.id);
                }
                Prefs().enabledAiToolIds = next.toList();
                setState(() {});
              },
              title: Text(tool.displayName(l10n)),
              description: Text(tool.description(l10n)),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () async {
                if (await confirmToolReset(context) && mounted) {
                  setState(() {});
                }
              },
              child: Text(l10n.commonReset),
            ),
          ),
        ],
      ),
    );

    return settingsSections(sections: [
      SettingsSection(
        title: Text(L10n.of(context).settingsAiServices),
        tiles: [
          SettingsTile.navigation(
            title: Text(l10n.settingsAiProviders),
            description: _buildProviderDescription(),
            onPressed: (context) {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => const AiProviderListPage(),
                ),
              );
            },
          ),
          SettingsTile.navigation(
            title: Text(l10n.aiSceneRoutingTitle),
            onPressed: (context) => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AiScenarioSettingsPage()),
            ),
          ),
          CustomSettingsTile(
              child: _AiRpmTile(setState: () => setState(() {}))),
        ],
      ),
      SettingsSection(
        title: Text(l10n.aiPersonaSectionTitle),
        tiles: [
          SettingsTile.navigation(
            leading: const Icon(Icons.forum_outlined),
            title: Text(l10n.aiManageChats),
            onPressed: (context) => Navigator.push(context,
                MaterialPageRoute<void>(builder: (_) => const AiChatPage())),
          ),
          SettingsTile.navigation(
              leading: const Icon(Icons.lightbulb_outline),
              title: Text(l10n.aiPersonalMemory),
              onPressed: (context) => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => const PersonalMemoryPage()))),
          SettingsTile.switchTile(
            leading: const Icon(Icons.keyboard_return_outlined),
            title: Text(l10n.enterSendsMessage),
            description: Text(Prefs().enterSendsMessage
                ? l10n.enterSendsMessageOn
                : l10n.enterSendsMessageOff),
            initialValue: Prefs().enterSendsMessage,
            onToggle: (value) =>
                setState(() => Prefs().enterSendsMessage = value),
          ),
          SettingsTile.navigation(
            title: Text(l10n.aiTitleScene),
            description: Text(l10n.aiTitleExcerpt),
            onPressed: (context) =>
                showAiScenarioSettings(context, AiScenario.title),
          ),
          SettingsTile.navigation(
            title: Text(l10n.aiFollowUpSuggestionsToggle),
            description: Text(getAiRoute(AiScenario.followUp) == null
                ? l10n.aiFollowTogether
                : l10n.aiFollowExtra),
            onPressed: (context) async {
              await showAiScenarioSettings(context, AiScenario.followUp);
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      SettingsSection(
        title: Text(L10n.of(context).settingsAiChatDisplay),
        tiles: [
          aiChatDisplayModeTile(),
          if (Prefs().aiChatDisplayMode != AiChatDisplayMode.popup)
            aiPanelPositionTile(),
        ],
      ),
      SettingsSection(
        title: Text(l10n.aiSystemSection),
        tiles: [
          _personaTile(l10n),
          SettingsTile.navigation(
              leading: const Icon(Icons.compress_outlined),
              title: Text(l10n.compactSettings),
              onPressed: (context) => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => const CompactionSettingsPage()))),
          if (legacyTemplatesToCopy() case final templates?)
            SettingsTile.navigation(
                leading: const Icon(Icons.copy_all_outlined),
                title: Text(l10n.chatLegacyCopy),
                description: Text(l10n.chatLegacyHint),
                onPressed: (context) async {
                  try {
                    await Clipboard.setData(ClipboardData(text: templates));
                    if (Prefs().prefs.get('userPrompts') == templates) {
                      await Prefs()
                          .prefs
                          .setBool('legacyTemplatesCopied', true);
                    }
                    if (mounted) {
                      setState(() {});
                      AnxToast.show(l10n.notesPageCopied);
                    }
                  } on PlatformException {
                    if (mounted) AnxToast.show(l10n.commonFailed);
                  }
                }),
          SettingsTile.navigation(
            title: Text(l10n.aiCustomSystemPrompt),
            description: Text(
              Prefs().aiCustomSystemPrompt.trim().isNotEmpty
                  ? Prefs().aiCustomSystemPrompt.trim()
                  : l10n.aiCustomSystemPromptHint,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            onPressed: (context) => _showCustomSystemPromptDialog(context),
          ),
        ],
      ),
      SettingsSection(
        title: Text(l10n.aiSkills),
        tiles: [
          SettingsTile.switchTile(
              title: Text(l10n.aiCallReadingSkill),
              description: Text(l10n.aiSkillsHelp),
              initialValue: Prefs().useReadingSkills,
              onToggle: (v) => setState(() => Prefs().useReadingSkills = v)),
          SettingsTile.navigation(
              title: Text(l10n.aiSkills),
              leading: const Icon(Icons.auto_stories_outlined),
              onPressed: (context) => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) =>
                          const CompanionCatalogPage(skills: true)))),
        ],
      ),
      SettingsSection(
        title: Text(l10n.settingsAiTools),
        tiles: [
          SettingsTile.navigation(
              leading: const Icon(Icons.public),
              title: Text(l10n.tavilyTitle),
              description: Text(l10n.tavilyDescription),
              onPressed: (context) => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => const TavilySearchPage()))),
          for (final agent in SearchAgent.values) _searchAgentTile(agent, l10n),
          toolsTile,
        ],
      ),
    ]);
  }

  SettingsTile _searchAgentTile(SearchAgent agent, L10n l10n) {
    final web = agent == SearchAgent.web;
    final title = web ? l10n.webAgentTitle : l10n.bookAgentTitle;
    final current = agent.route;
    final provider = agent.provider;
    final label = current == null
        ? l10n.searchAgentOff
        : provider == null
            ? '${current.providerId} · ${current.model} · ${l10n.aiSceneUnavailable}'
            : [
                if (agent.managed) l10n.aiCloudTaskDefault,
                aiModelLabel(loadAiProviders(), provider, provider.model),
              ].join(' · ');
    return SettingsTile.navigation(
      key: ValueKey('search-agent-${agent.name}'),
      leading: Icon(web ? Icons.travel_explore : Icons.manage_search),
      title: Text(title),
      description:
          Text('$label\n${web ? l10n.webAgentHint : l10n.bookAgentHint}'),
      onPressed: (context) async {
        await showSearchAgentSettings(context, agent);
        if (mounted) setState(() {});
      },
    );
  }

  // Build description showing current selected provider
  Widget? _buildProviderDescription() {
    ref.watch(aiProvidersProvider);
    final provider =
        ref.read(aiProvidersProvider.notifier).getSelectedProvider();
    if (provider == null) {
      return null;
    }
    return Text(provider.title);
  }

  AbstractSettingsTile _personaTile(L10n l10n) => SettingsTile.navigation(
      leading: const Icon(Icons.person_outline),
      title: Text(l10n.aiPersonaLabel),
      description: Text(CompanionCatalog.roleLabel(l10n)),
      onPressed: (context) async {
        await Navigator.push(
            context,
            MaterialPageRoute<void>(
                builder: (_) => const CompanionCatalogPage(skills: false)));
        if (mounted) setState(() {});
      });

  Future<void> _showCustomSystemPromptDialog(BuildContext context) async {
    final l10n = L10n.of(context);
    var draft = Prefs().aiCustomSystemPrompt;
    final value = await showDialog<String>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.aiCustomSystemPrompt),
        content: TextFormField(
          initialValue: draft,
          onChanged: (value) => draft = value,
          maxLines: 7,
          minLines: 3,
          decoration: InputDecoration(
            hintText: l10n.aiCustomSystemPromptHint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: Text(l10n.commonReset),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, draft.trim()),
            child: Text(l10n.commonSave),
          ),
        ],
      ),
    );
    if (!mounted || value == null) return;
    Prefs().aiCustomSystemPrompt = value;
    setState(() {});
    if (value.isNotEmpty) AnxToast.show(l10n.commonSaveSuccess);
  }

  // AI chat display mode configuration
  AbstractSettingsTile aiChatDisplayModeTile() {
    final l10n = L10n.of(context);
    return CustomSettingsTile(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.settingsAiChatDisplayMode,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: AnxSegmentedButton<AiChatDisplayMode>(
                    segments: [
                      SegmentButtonItem(
                        value: AiChatDisplayMode.adaptive,
                        label: l10n.settingsAiChatDisplayModeAdaptive,
                        icon: const Icon(Icons.auto_awesome, size: 18),
                      ),
                      SegmentButtonItem(
                        value: AiChatDisplayMode.split,
                        label: l10n.settingsAiChatDisplayModeSplit,
                        icon: const Icon(Icons.splitscreen, size: 18),
                      ),
                      SegmentButtonItem(
                        value: AiChatDisplayMode.popup,
                        label: l10n.settingsAiChatDisplayModePopup,
                        icon: const Icon(Icons.open_in_new, size: 18),
                      ),
                    ],
                    selected: {Prefs().aiChatDisplayMode},
                    onSelectionChanged: (Set<AiChatDisplayMode> selected) {
                      if (selected.isNotEmpty) {
                        Prefs().aiChatDisplayMode = selected.first;
                        setState(() {});
                      }
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // AI panel position configuration (only shown when not in popup mode)
  AbstractSettingsTile aiPanelPositionTile() {
    final l10n = L10n.of(context);
    return CustomSettingsTile(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.settingsAiPanelPosition,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: AnxSegmentedButton<AiPanelPositionEnum>(
                    segments: [
                      SegmentButtonItem(
                        value: AiPanelPositionEnum.bottom,
                        label: l10n.settingsAiPanelPositionBottom,
                        icon: const Icon(Icons.vertical_align_bottom, size: 18),
                      ),
                      SegmentButtonItem(
                        value: AiPanelPositionEnum.right,
                        label: l10n.settingsAiPanelPositionRight,
                        icon: const Icon(Icons.border_right, size: 18),
                      ),
                    ],
                    selected: {Prefs().aiPanelPosition},
                    onSelectionChanged: (Set<AiPanelPositionEnum> selected) {
                      if (selected.isNotEmpty) {
                        Prefs().aiPanelPosition = selected.first;
                        setState(() {});
                      }
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showAiScenarioSettings(
    BuildContext context, AiScenario scenario) async {
  await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => AiScenarioSettingsPage(focus: scenario),
      ));
}

class AiScenarioSettingsPage extends ConsumerStatefulWidget {
  const AiScenarioSettingsPage({super.key, this.focus});

  final AiScenario? focus;

  @override
  ConsumerState<AiScenarioSettingsPage> createState() =>
      _AiScenarioSettingsPageState();
}

class _AiScenarioSettingsPageState
    extends ConsumerState<AiScenarioSettingsPage> {
  String _default(L10n l10n, AiScenario scenario) => switch (scenario) {
        AiScenario.title => l10n.aiTitleDefault,
        AiScenario.followUp => l10n.aiFollowInline,
        _ => l10n.aiSceneGlobal,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final providers = ref.watch(aiProvidersProvider);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.aiSceneRoutingTitle)),
      body: SafeArea(
        child: ListView(
          children: [
            Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                child: Text(
                    CloudAi.active
                        ? l10n.cloudServicesManaged
                        : l10n.aiSceneSwitchHint,
                    style: Theme.of(context).textTheme.bodySmall)),
            if (!providers.any((p) =>
                p.enabled &&
                CloudAi.available(p) &&
                p.url.trim().isNotEmpty &&
                p.availableModels.isNotEmpty))
              ListTile(
                leading: const Icon(Icons.settings_outlined),
                title: Text(l10n.settingsAiProviders),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const AiProviderListPage())),
              ),
            if (widget.focus case final scenario?)
              _tile(l10n, providers, scenario)
            else
              for (final (label, scenarios) in [
                (l10n.aiSceneGroupChat, const [AiScenario.chat]),
                (
                  l10n.aiSceneGroupReading,
                  const [
                    AiScenario.inline,
                    AiScenario.translate,
                    AiScenario.ocr,
                  ]
                ),
                (
                  l10n.aiSceneGroupAssistant,
                  const [AiScenario.title, AiScenario.followUp]
                ),
              ]) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Text(label,
                      style: Theme.of(context).textTheme.titleSmall),
                ),
                for (final scenario in scenarios)
                  _tile(l10n, providers, scenario),
              ],
          ],
        ),
      ),
    );
  }

  Widget _tile(L10n l10n, List<AiProvider> providers, AiScenario scenario) {
    final route = getAiRoute(scenario);
    final enabled = isAiScenarioEnabled(scenario);
    final remoteDefault =
        (scenario == AiScenario.title || scenario == AiScenario.followUp) &&
            route == null;
    final destination =
        aiDestination(providers, remoteDefault ? AiScenario.chat : scenario);
    final provider =
        providers.where((p) => p.id == destination.providerId).firstOrNull;
    final model = destination.model;
    final issue = destination.endpoint != null &&
            provider != null &&
            provider.availableModels.contains(model) &&
            modelEndpoint(provider, model) != destination.endpoint
        ? l10n.aiSessionTargetChanged
        : aiModelIssue(l10n, provider, model);
    final canSetEffort = remoteDefault
        ? scenario == AiScenario.title &&
            providers.any((p) =>
                p.enabled &&
                p.availableModels
                    .any((id) => supportsScenarioEffort(scenario, p, id)))
        : provider != null &&
            provider.enabled &&
            provider.availableModels.contains(model) &&
            supportsScenarioEffort(scenario, provider, model);
    final details = [
      if (route == null) _default(l10n, scenario),
      if (route != null &&
          scenario == AiScenario.followUp &&
          cloudTaskManaged('followUp'))
        l10n.aiCloudTaskDefault,
      if (remoteDefault) l10n.aiNewChatDefault,
      if (provider != null && issue == null)
        aiModelLabel(providers, provider, model)
      else ...[
        if (provider != null)
          provider.title
        else if (route != null ||
            Prefs().prefs.containsKey('selectedAiService'))
          destination.providerId,
        if (model.isNotEmpty) model,
      ],
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ListTile(
        key: ValueKey(scenario),
        title: Text(scenario == AiScenario.title
            ? l10n.aiAllowTitles
            : aiScenarioLabel(l10n, scenario)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (details.isNotEmpty) Text(details.join(' · ')),
            if (scenario == AiScenario.title)
              Text(l10n.aiTitleExcerpt,
                  style: Theme.of(context).textTheme.bodySmall),
            if (scenario == AiScenario.followUp)
              Text(route == null ? l10n.aiFollowTogether : l10n.aiFollowExtra,
                  style: Theme.of(context).textTheme.bodySmall),
            if (issue != null && enabled)
              Text(remoteDefault ? '${l10n.aiNewChatDefault} · $issue' : issue,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ),
        trailing: Switch.adaptive(
          key: ValueKey('scene-${scenario.name}'),
          value: enabled,
          onChanged: (v) async {
            await setAiScenarioEnabled(scenario, v);
            if (mounted) setState(() {});
          },
        ),
        onTap: cloudManagedScene(scenario)
            ? null
            : () => _choose(l10n, scenario, route),
      ),
      if (scenario == AiScenario.title)
        SwitchListTile.adaptive(
          key: const ValueKey('scene-title-auto'),
          title: Text(l10n.aiTitleFirstReply),
          subtitle: Text(enabled ? l10n.aiTitleManual : l10n.aiSceneOff),
          value: enabled && automaticAiTitles,
          onChanged: enabled
              ? (value) => setState(() => automaticAiTitles = value)
              : null,
        ),
      if (enabled && canSetEffort)
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _effortButton(l10n, scenario)),
    ]);
  }

  Widget _effortButton(L10n l10n, AiScenario scenario) {
    final current = getScenarioEffort(scenario) ?? AiReasoningEffort.auto;
    String label(AiReasoningEffort effort) => switch (effort) {
          AiReasoningEffort.auto => l10n.settingsAiProviderReasoningEffortAuto,
          AiReasoningEffort.low => l10n.settingsAiProviderReasoningEffortLow,
          AiReasoningEffort.medium =>
            l10n.settingsAiProviderReasoningEffortMedium,
          AiReasoningEffort.high => l10n.settingsAiProviderReasoningEffortHigh,
        };
    final display = label(current);
    if (cloudManagedScene(scenario) ||
        (scenario == AiScenario.followUp && cloudTaskManaged('followUp'))) {
      return Text('${l10n.settingsAiProviderReasoningEffort} · $display');
    }
    return TextButton.icon(
      key: ValueKey('effort-${scenario.name}'),
      style: TextButton.styleFrom(
          padding: EdgeInsets.zero, alignment: Alignment.centerLeft),
      icon: const Icon(Icons.tune, size: 16),
      label: Text('${l10n.settingsAiProviderReasoningEffort} · $display'),
      onPressed: () async {
        final selected = await showDialog<AiReasoningEffort>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(
                '${aiScenarioLabel(l10n, scenario)} · ${l10n.settingsAiProviderReasoningEffort}'),
            children: [
              for (final option in AiReasoningEffort.values)
                ListTile(
                  title: Text(label(option)),
                  selected: current == option,
                  trailing: current == option ? const Icon(Icons.check) : null,
                  onTap: () => Navigator.pop(context, option),
                ),
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Text(l10n.aiEffortHint,
                    style: Theme.of(context).textTheme.bodySmall),
              ),
            ],
          ),
        );
        if (selected == null) return;
        await setScenarioEffort(scenario, selected);
        if (mounted) setState(() {});
      },
    );
  }

  Future<void> _choose(L10n l10n, AiScenario scenario, AiRoute? current) async {
    final scope = CloudAi.scope;
    final shared =
        scenario == AiScenario.followUp && cloudTaskManaged('followUp');
    final selection = await _chooseModel(context, l10n, current,
        aiScenarioLabel(l10n, scenario), _default(l10n, scenario),
        scenario: scenario,
        managed: shared,
        defaultRoute: shared ? cloudOptionalRoute('followUp') : null);
    if (selection == null || scope != CloudAi.scope) return;
    await setAiRoute(
        scenario, selection.route?.bind(ref.read(aiProvidersProvider)));
    if (mounted) setState(() {});
  }
}

class _AiRpmTile extends StatefulWidget {
  const _AiRpmTile({required this.setState});

  final VoidCallback setState;

  @override
  State<_AiRpmTile> createState() => _AiRpmTileState();
}

class _AiRpmTileState extends State<_AiRpmTile> {
  late TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    final rpm = Prefs().aiRpm;
    _controller = TextEditingController(text: rpm == 0 ? '' : rpm.toString());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ListTile(
      title: Text(l10n.settingsAiRpm),
      subtitle: Text(
        '${l10n.settingsAiRpmTip}\n${l10n.aiRpmCoverage}',
        style: TextStyle(fontSize: 12, color: Colors.grey[600]),
      ),
      trailing: SizedBox(
        width: 80,
        child: TextField(
          controller: _controller,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          textAlign: TextAlign.center,
          decoration: const InputDecoration(
            hintText: '0',
            border: OutlineInputBorder(),
            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            isDense: true,
          ),
          onChanged: (value) {
            Prefs().aiRpm = int.tryParse(value) ?? 0;
            widget.setState();
          },
        ),
      ),
    );
  }
}

/// Keep the original payload intact, including older template fields the
/// current schema no longer understands. Only a successful copy dismisses it.
String? legacyTemplatesToCopy() {
  final prefs = Prefs().prefs;
  final raw = prefs.get('userPrompts');
  if (prefs.get('legacyTemplatesCopied') == true || raw is! String) return null;
  try {
    final rows = jsonDecode(raw);
    if (rows is List &&
        rows.any((row) =>
            row is Map &&
            row['content'] is String &&
            (row['content'] as String).trim().isNotEmpty)) {
      return raw;
    }
  } on FormatException {
    // An unreadable preference is left alone.
  }
  return null;
}

Future<void> showAiScenarioIssue(BuildContext context, AiScenario scenario,
    {AiRoute? route}) async {
  final l = L10n.of(context);
  final issue = aiScenarioIssue(l, loadAiProviders(), scenario, route: route);
  if (issue == null) return;
  final open = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(l.settingsAi),
      content: Text(issue),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx), child: Text(l.commonCancel)),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.aiSceneRoutingTitle)),
      ],
    ),
  );
  if (open == true && context.mounted) {
    await showAiScenarioSettings(context, scenario);
  }
}

Future<({AiRoute? route})?> showAiSessionModelPicker(
    BuildContext context, AiRoute? current) {
  final l = L10n.of(context);
  return _chooseModel(
      context, l, current, l.aiSessionModel, l.aiSessionFollowScenario,
      scenario: AiScenario.chat);
}

Future<void> showSearchAgentSettings(BuildContext context, SearchAgent agent,
    {String? sessionId}) async {
  final l = L10n.of(context);
  final scope = CloudAi.scope;
  final inChat = sessionId != null;
  final inherited = agent.provider;
  final temporary = SessionTools(sessionId).agentChoice(agent.name);
  const off = AiRoute(providerId: '', model: 'off');
  final current = !inChat
      ? agent.route
      : temporary == null
          ? null
          : temporary == 'off'
              ? off
              : agent.routeFor(sessionId);
  final selection = await _chooseModel(
      context,
      l,
      current,
      agent == SearchAgent.web ? l.webAgentTitle : l.bookAgentTitle,
      inChat
          ? [
              agent.managed && inherited != null
                  ? l.aiCloudTaskDefault
                  : l.aiSessionFollowScenario,
              if (inherited == null)
                agent.route == null ? l.searchAgentOff : l.aiSceneUnavailable,
            ].join(' · ')
          : l.searchAgentOff,
      off: inChat ? off : null,
      managed: !inChat && agent.managed,
      defaultRoute: cloudOptionalRoute(agent.task));
  if (selection == null || scope != CloudAi.scope) return;
  if (sessionId != null) {
    final disabled = selection.route == off;
    await agent.selectFor(sessionId, disabled ? null : selection.route,
        off: disabled);
  } else {
    await agent.select(selection.route);
  }
}

Future<({AiRoute? route})?> _chooseModel(BuildContext context, L10n l10n,
    AiRoute? current, String title, String fallback,
    {AiScenario? scenario,
    AiRoute? defaultRoute,
    bool managed = false,
    AiRoute? off}) {
  var filter = '';
  // Dismissing the picker and choosing the default have different effects.
  return showDialog<({AiRoute? route})>(
    context: context,
    builder: (context) => Consumer(builder: (context, ref, _) {
      final providers = ref.watch(aiProvidersProvider);
      final titles = <String, int>{};
      for (final p in providers) {
        titles[p.title] = (titles[p.title] ?? 0) + 1;
      }
      String service(AiProvider p) {
        final host = Uri.tryParse(p.url)?.host;
        return titles[p.title]! > 1 && host != null && host.isNotEmpty
            ? '${p.title} · $host'
            : p.title;
      }

      final options = <AiRoute, String>{};
      final problems = <String, String>{};
      for (final provider in providers) {
        final models = provider.availableModels;
        final issue = aiModelIssue(l10n, provider, models.firstOrNull ?? '');
        if (issue != null) {
          problems[provider.id] = issue;
          continue;
        }
        for (final model in models) {
          options[AiRoute(providerId: provider.id, model: model)] =
              aiModelLabel(providers, provider, model);
        }
      }
      final selected = current ??
          (scenario == null
              ? null
              : aiDestination(
                  providers,
                  switch (scenario) {
                    AiScenario.title || AiScenario.followUp => AiScenario.chat,
                    _ => scenario,
                  }));
      final selectedProvider =
          providers.where((p) => p.id == selected?.providerId).firstOrNull;
      final moved = current?.endpoint != null &&
          selectedProvider != null &&
          options.containsKey(current) &&
          current!.endpoint != modelEndpoint(selectedProvider, current.model);
      final invalid = selected != null &&
          selected != off &&
          !options.containsKey(selected) &&
          (current != null ||
              selectedProvider != null ||
              Prefs().prefs.containsKey('selectedAiService'));
      if (invalid) problems.remove(selected.providerId);
      final choices =
          cloudModelChoices(l10n, options, defaultRoute, managed: managed);
      return StatefulBuilder(builder: (context, update) {
        final matches = choices.entries
            .where((entry) =>
                entry.value.toLowerCase().contains(filter) ||
                providers.any((p) =>
                    p.id == entry.key.providerId &&
                    p.title.toLowerCase().contains(filter)))
            .toList();
        Widget choice(AiRoute? route, String label) => ListTile(
              title: Text(label),
              selected: !moved && route == current,
              trailing:
                  !moved && route == current ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(context, (route: route)),
            );
        Widget repair(String label, String issue) => ListTile(
              title: Text(label),
              subtitle: Text(issue,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
              trailing: const Icon(Icons.build_outlined),
              onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => const AiProviderListPage())),
            );
        final header = <Widget>[
          choice(null, fallback),
          if (moved)
            ListTile(
                subtitle: Text(l10n.aiSessionTargetChanged,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error))),
          if (off != null) choice(off, l10n.searchAgentOff),
          if (managed && choices.isEmpty)
            ListTile(title: Text(l10n.cloudServicesManaged)),
          if (invalid)
            repair(
                [
                  selectedProvider == null
                      ? selected.providerId
                      : service(selectedProvider),
                  if (selected.model.isNotEmpty) selected.model,
                ].join(' · '),
                aiModelIssue(l10n, selectedProvider, selected.model)!),
          if (!managed && matches.isEmpty)
            ListTile(
                title: Text(options.isEmpty
                    ? l10n.aiSceneNoModels
                    : l10n.aiCatalogNoResults)),
        ];
        final unavailable = <Widget>[
          for (final p in providers)
            if (problems[p.id] case final issue?)
              if (filter.isEmpty ||
                  p.title.toLowerCase().contains(filter) ||
                  p.availableModels
                      .any((model) => model.toLowerCase().contains(filter)))
                repair(
                    [
                      p.title,
                      if (Uri.tryParse(p.url)?.host case final host?
                          when host.isNotEmpty)
                        host
                    ].join(' · '),
                    issue),
        ];
        return AlertDialog(
          title: Text(title),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          content: SizedBox(
            width: 440,
            height: 420,
            child: Column(
              children: [
                if (!managed && options.isNotEmpty)
                  TextField(
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: l10n.aiCatalogFilter,
                    ),
                    onChanged: (value) =>
                        update(() => filter = value.trim().toLowerCase()),
                  ),
                Expanded(
                  child: ListView.builder(
                    itemCount:
                        header.length + matches.length + unavailable.length,
                    itemBuilder: (_, index) {
                      if (index < header.length) return header[index];
                      final i = index - header.length;
                      if (i >= matches.length) {
                        return unavailable[i - matches.length];
                      }
                      final entry = matches[i];
                      return choice(entry.key, entry.value);
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                      builder: (_) => const AiProviderListPage())),
              child: Text(l10n.aiRepairSelection),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.commonCancel),
            ),
          ],
        );
      });
    }),
  );
}
