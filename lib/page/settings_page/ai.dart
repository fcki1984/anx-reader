import 'package:anx_reader/service/ai/search/search_settings.dart';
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
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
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
              onPressed: () {
                Prefs().resetEnabledAiTools();
                setState(() {});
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
          SettingsTile.switchTile(
            title: Text(l10n.aiTitleAuto),
            description: Text(l10n.aiTitleAutoHint),
            initialValue: Prefs().autoChatTitles,
            onToggle: (value) => setState(() => Prefs().autoChatTitles = value),
          ),
          SettingsTile.navigation(
            title: Text(l10n.aiFollowUpSuggestionsToggle),
            description: Text(l10n.aiFollowUpSuggestionsDesc),
            onPressed: (context) =>
                showAiScenarioSettings(context, AiScenario.followUp),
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
          if ((Prefs().prefs.getString('userPrompts') ?? '')
                  .trim()
                  .isNotEmpty &&
              Prefs().prefs.getString('userPrompts') != '[]' &&
              Prefs().prefs.getBool('legacyTemplatesCopied') != true)
            SettingsTile.navigation(
                leading: const Icon(Icons.copy_all_outlined),
                title: Text(l10n.chatLegacyCopy),
                description: Text(l10n.chatLegacyHint),
                onPressed: (context) async {
                  await Clipboard.setData(ClipboardData(
                      text: Prefs().prefs.getString('userPrompts')!));
                  await Prefs().prefs.setBool('legacyTemplatesCopied', true);
                  if (mounted) {
                    setState(() {});
                    AnxToast.show(l10n.notesPageCopied);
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
            ? l10n.aiSceneUnavailable
            : '${provider.title} · ${provider.model}';
    return SettingsTile.navigation(
      key: ValueKey('search-agent-${agent.name}'),
      leading: Icon(web ? Icons.travel_explore : Icons.manage_search),
      title: Text(title),
      description:
          Text('$label\n${web ? l10n.webAgentHint : l10n.bookAgentHint}'),
      onPressed: (context) async {
        final selection = await _chooseModel(context, l10n,
            ref.read(aiProvidersProvider), current, title, l10n.searchAgentOff);
        if (selection == null) return;
        await agent.select(selection.route);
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

  void _showCustomSystemPromptDialog(BuildContext context) {
    final l10n = L10n.of(context);
    final controller =
        TextEditingController(text: Prefs().aiCustomSystemPrompt);
    SmartDialog.show(
      builder: (ctx) => AlertDialog(
        title: Text(l10n.aiCustomSystemPrompt),
        content: TextField(
          controller: controller,
          maxLines: 7,
          minLines: 3,
          decoration: InputDecoration(
            hintText: l10n.aiCustomSystemPromptHint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Prefs().aiCustomSystemPrompt = '';
              setState(() {});
              SmartDialog.dismiss();
            },
            child: Text(l10n.commonReset),
          ),
          TextButton(
            onPressed: () {
              Prefs().aiCustomSystemPrompt = controller.text.trim();
              setState(() {});
              SmartDialog.dismiss();
              AnxToast.show(l10n.commonSaveSuccess);
            },
            child: Text(l10n.commonSave),
          ),
        ],
      ),
      onDismiss: () => controller.dispose(),
    );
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
  String _title(L10n l10n, AiScenario scenario) => switch (scenario) {
        AiScenario.chat => l10n.aiChat,
        AiScenario.title => l10n.aiTitleScene,
        AiScenario.inline => l10n.aiSceneThought,
        AiScenario.followUp => l10n.aiFollowUpSuggestionsToggle,
        AiScenario.translate => l10n.aiSceneTranslation,
        AiScenario.ocr => l10n.aiSceneOcr,
      };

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
                child: Text(l10n.aiSceneSwitchHint,
                    style: Theme.of(context).textTheme.bodySmall)),
            if (!providers.any((p) =>
                p.enabled &&
                p.hasValidKey &&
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
    final providerId = route?.providerId ?? Prefs().selectedAiService;
    final provider = resolveAiProvider(providers, scenario) ??
        providers.where((p) => p.id == providerId).firstOrNull;
    final model = route != null && route.model.isNotEmpty
        ? route.model
        : provider == null
            ? ''
            : defaultAiModel(provider);
    final issue = remoteDefault ? null : _modelIssue(l10n, provider, model);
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
      if (!remoteDefault && provider != null) provider.title,
      if (!remoteDefault && model.isNotEmpty) model,
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ListTile(
        key: ValueKey(scenario),
        title: Text(_title(l10n, scenario)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (details.isNotEmpty) Text(details.join(' · ')),
            if (scenario == AiScenario.followUp)
              Text(l10n.aiFollowSeparateHint,
                  style: Theme.of(context).textTheme.bodySmall),
            if (issue != null && enabled)
              Text(issue,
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
        onTap: () => _choose(l10n, providers, scenario, route),
      ),
      if (enabled && canSetEffort)
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _effortButton(
                l10n,
                scenario,
                remoteDefault
                    ? AiReasoningEffort.auto
                    : provider?.reasoningEffort)),
    ]);
  }

  Widget _effortButton(
      L10n l10n, AiScenario scenario, AiReasoningEffort? effective) {
    final current = getScenarioEffort(scenario) ?? effective;
    String label(AiReasoningEffort effort) => switch (effort) {
          AiReasoningEffort.auto => l10n.settingsAiProviderReasoningEffortAuto,
          AiReasoningEffort.low => l10n.settingsAiProviderReasoningEffortLow,
          AiReasoningEffort.medium =>
            l10n.settingsAiProviderReasoningEffortMedium,
          AiReasoningEffort.high => l10n.settingsAiProviderReasoningEffortHigh,
        };
    final display = current == null ? l10n.aiTitleDefault : label(current);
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
                '${_title(l10n, scenario)} · ${l10n.settingsAiProviderReasoningEffort}'),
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

  Future<void> _choose(L10n l10n, List<AiProvider> providers,
      AiScenario scenario, AiRoute? current) async {
    final selection = await _chooseModel(context, l10n, providers, current,
        _title(l10n, scenario), _default(l10n, scenario));
    if (selection == null) return;
    await setAiRoute(scenario, selection.route);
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
        l10n.settingsAiRpmTip,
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

String? _modelIssue(L10n l10n, AiProvider? provider, String model) {
  if (provider == null) return l10n.aiSceneUnavailable;
  if (!provider.enabled) return l10n.aiSceneDisabled;
  if (!provider.availableModels.contains(model)) {
    return l10n.aiSceneUnavailable;
  }
  if (!provider.hasValidKey) return l10n.settingsAiProviderNoValidKeys;
  if (provider.url.trim().isEmpty) return l10n.aiCatalogMissing;
  return null;
}

Future<({AiRoute? route})?> _chooseModel(
    BuildContext context,
    L10n l10n,
    List<AiProvider> providers,
    AiRoute? current,
    String title,
    String fallback) {
  final options = <AiRoute, String>{
    for (final provider in providers)
      for (final model in provider.availableModels)
        if (_modelIssue(l10n, provider, model) == null)
          AiRoute(providerId: provider.id, model: model):
              '${provider.title} · $model',
  };
  var filter = '';
  // Dismissing the picker and choosing the default have different effects.
  return showDialog<({AiRoute? route})>(
    context: context,
    builder: (context) => StatefulBuilder(builder: (context, update) {
      final matches = options.entries
          .where((entry) => entry.value.toLowerCase().contains(filter))
          .toList();
      Widget choice(AiRoute? route, String label) => ListTile(
            title: Text(label),
            selected: route == current,
            trailing: route == current ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(context, (route: route)),
          );
      return AlertDialog(
        title: Text(title),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        content: SizedBox(
          width: 440,
          height: 420,
          child: Column(
            children: [
              if (options.isNotEmpty)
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
                  itemCount: matches.isEmpty ? 2 : matches.length + 1,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      return choice(null, fallback);
                    }
                    if (matches.isEmpty) {
                      return ListTile(
                          title: Text(options.isEmpty
                              ? l10n.aiSceneNoModels
                              : l10n.aiCatalogNoResults));
                    }
                    final entry = matches[index - 1];
                    return choice(entry.key, entry.value);
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
        ],
      );
    }),
  );
}
