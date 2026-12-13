import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_prompts.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_cache_count.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/user_prompts.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/widgets/common/anx_button.dart';
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/delete_confirm.dart';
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
  // User prompts state
  String? _expandedUserPromptId;
  bool _editAllowTool = false;
  final Map<String, TextEditingController> _userPromptNameControllers = {};
  final Map<String, TextEditingController> _userPromptContentControllers = {};

  @override
  void dispose() {
    // Clean up user prompt controllers
    for (var controller in _userPromptNameControllers.values) {
      controller.dispose();
    }
    for (var controller in _userPromptContentControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);

    List<Map<String, dynamic>> prompts = [
      {
        "identifier": AiPrompts.test,
        "title": l10n.settingsAiPromptTest,
        "variables": ["language_locale"],
      },
      {
        "identifier": AiPrompts.summaryTheChapter,
        "title": l10n.settingsAiPromptSummaryTheChapter,
        "variables": [],
      },
      {
        "identifier": AiPrompts.summaryTheBook,
        "title": l10n.settingsAiPromptSummaryTheBook,
        "variables": [],
      },
      {
        "identifier": AiPrompts.summaryThePreviousContent,
        "title": l10n.settingsAiPromptSummaryThePreviousContent,
        "variables": ["previous_content"],
      },
      {
        "identifier": AiPrompts.translate,
        "title": l10n.settingsAiPromptTranslateAndDictionary,
        "variables": ["text", "to_locale", "from_locale", "contextText"],
      },
      {
        "identifier": AiPrompts.fullTextTranslate,
        "title": l10n.settingsAiPromptFullTextTranslate,
        "variables": ["text", "to_locale", "from_locale"],
      },
      {
        "identifier": AiPrompts.mindmap,
        "title": l10n.settingsAiPromptMindmap,
        "variables": [],
      },
      {
        "identifier": AiPrompts.ocr,
        "title": l10n.settingsAiPromptOcr,
        "variables": [],
      },
      {
        "identifier": AiPrompts.studyCards,
        "title": l10n.settingsAiPromptStudyCards,
        "variables": [],
      },
      {
        "identifier": AiPrompts.notesDigest,
        "title": l10n.settingsAiPromptNotesDigest,
        "variables": [],
      },
    ];

    var promptTile = CustomSettingsTile(
      child: ListView.builder(
        physics: const NeverScrollableScrollPhysics(),
        shrinkWrap: true,
        itemCount: prompts.length,
        itemBuilder: (context, index) {
          final promptIdentifier = prompts[index]["identifier"] as AiPrompts;
          return SettingsTile.navigation(
            title: Text(prompts[index]["title"]),
            onPressed: (context) {
              SmartDialog.show(builder: (context) {
                final controller = TextEditingController(
                  text: Prefs().getAiPrompt(promptIdentifier),
                );

                return AlertDialog(
                  title: Text(prompts[index]["title"]),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextField(
                        maxLines: 10,
                        controller: controller,
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                        ),
                      ),
                      Wrap(
                        children: [
                          for (var variable in prompts[index]["variables"])
                            TextButton(
                              onPressed: () {
                                // insert the variables at the cursor
                                if (controller.selection.start == -1 ||
                                    controller.selection.end == -1) {
                                  return;
                                }

                                controller.text = controller.text.replaceRange(
                                  controller.selection.start,
                                  controller.selection.end,
                                  '{{$variable}}',
                                );
                              },
                              child: Text(
                                '{{$variable}}',
                              ),
                            ),
                        ],
                      )
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () {
                        Prefs().deleteAiPrompt(promptIdentifier);
                        controller.text = Prefs().getAiPrompt(promptIdentifier);
                      },
                      child: Text(L10n.of(context).commonReset),
                    ),
                    TextButton(
                      onPressed: () {
                        Prefs().saveAiPrompt(
                          promptIdentifier,
                          controller.text,
                        );
                        SmartDialog.dismiss();
                        AnxToast.show(L10n.of(context).commonSaveSuccess);
                      },
                      child: Text(L10n.of(context).commonSave),
                    ),
                  ],
                );
              });
            },
          );
        },
      ),
    );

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
          // SettingsTile.navigation(
          //   leading: const Icon(Icons.chat),
          //   title: Text(L10n.of(context).aiChat),
          //   onPressed: (context) {
          //     Navigator.push(
          //       context,
          //       CupertinoPageRoute(
          //         builder: (context) => const AiChatPage(),
          //       ),
          //     );
          //   },
          // ),
        ],
      ),
      SettingsSection(
        title: Text(l10n.aiPersonaSectionTitle),
        tiles: [
          _personaTile(l10n),
          SettingsTile.switchTile(
            title: Text(l10n.aiTitleAuto),
            description: Text(l10n.aiTitleAutoHint),
            initialValue: Prefs().autoChatTitles,
            onToggle: (value) => setState(() => Prefs().autoChatTitles = value),
          ),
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
          SettingsTile.switchTile(
            initialValue: Prefs().aiShowFollowUpSuggestions,
            onToggle: (value) {
              Prefs().aiShowFollowUpSuggestions = value;
              setState(() {});
            },
            title: Text(l10n.aiFollowUpSuggestionsToggle),
            description: Text(l10n.aiFollowUpSuggestionsDesc),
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
        title: Row(children: [
          Flexible(child: Text(l10n.settingsAiPrompt)),
          IconButton(
              tooltip: l10n.guideHelp,
              icon: const Icon(Icons.info_outline, size: 19),
              onPressed: () => showDialog<void>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: Text(l10n.guideHelp),
                      content: SingleChildScrollView(
                          child: Text('${l10n.guideTips}\n\n${l10n.guideExample}')),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(MaterialLocalizations.of(ctx).okButtonLabel))
                      ],
                    ),
                  ))
        ]),
        tiles: [
          promptTile,
        ],
      ),
      SettingsSection(
        title: Text(L10n.of(context).settingsAiUserPrompts),
        tiles: [
          userPromptsTile(),
        ],
      ),
      SettingsSection(
        title: Text(l10n.settingsAiTools),
        tiles: [
          toolsTile,
        ],
      ),
      SettingsSection(
        title: Text(L10n.of(context).settingsAiCache),
        tiles: [
          CustomSettingsTile(
              child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Text(l10n.aiChatStorageHint))),
          CustomSettingsTile(
            child: ListTile(
              title: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(L10n.of(context).settingsAiCacheSize),
                  Text(
                    L10n.of(context).settingsAiCacheCurrentSize(ref
                        .watch(aiCacheCountProvider)
                        .when(
                            data: (value) => value,
                            loading: () => 0,
                            error: (error, stack) => 0)),
                  ),
                ],
              ),
              subtitle: Row(
                children: [
                  Text(Prefs().maxAiCacheCount.toString()),
                  Expanded(
                    child: Slider(
                      value: Prefs().maxAiCacheCount.toDouble(),
                      min: 0,
                      max: 1000,
                      divisions: 100,
                      label: Prefs().maxAiCacheCount.toString(),
                      onChanged: (value) {
                        Prefs().maxAiCacheCount = value.toInt();
                        setState(() {});
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
          SettingsTile.navigation(
              title: Text(L10n.of(context).settingsAiCacheClear),
              onPressed: (context) {
                SmartDialog.show(
                  builder: (context) => AlertDialog(
                    title: Text(L10n.of(context).commonConfirm),
                    actions: [
                      TextButton(
                        onPressed: () {
                          SmartDialog.dismiss();
                        },
                        child: Text(L10n.of(context).commonCancel),
                      ),
                      TextButton(
                        onPressed: () {
                          ref.read(aiCacheCountProvider.notifier).clearCache();
                          SmartDialog.dismiss();
                        },
                        child: Text(L10n.of(context).commonConfirm),
                      ),
                    ],
                  ),
                );
              }),
        ],
      ),
    ]);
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

  AbstractSettingsTile _personaTile(L10n l10n) {
    final current = Prefs().aiReadingPersona;
    return CustomSettingsTile(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.aiPersonaLabel,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final persona in AiReadingPersona.values)
                  ChoiceChip(
                    avatar: Icon(persona.icon, size: 16),
                    label: Text(persona.label(l10n)),
                    selected: persona == current,
                    onSelected: (_) {
                      Prefs().aiReadingPersona = persona;
                      setState(() {});
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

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

  // User prompts management methods
  AbstractSettingsTile userPromptsTile() {
    final userPrompts = ref.watch(userPromptsProvider);
    ref.read(userPromptsProvider.notifier);

    return CustomSettingsTile(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top button and hint
          Padding(
            padding: const EdgeInsets.all(8.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: AnxButton(
                    onPressed: _showAddPromptDialog,
                    child: Text(L10n.of(context).settingsAiUserPromptsAdd),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Icon(Icons.info_outline,
                        size: 16, color: Colors.grey),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        L10n.of(context).settingsAiUserPromptsHint,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey[600],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Prompts list
          if (userPrompts.isEmpty)
            Padding(
              padding: const EdgeInsets.all(16.0),
              child: Center(
                child: Text(
                  L10n.of(context).settingsAiUserPromptsEmpty,
                  style: TextStyle(color: Colors.grey[600]),
                ),
              ),
            )
          else
            ListView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: userPrompts.length,
              itemBuilder: (context, index) {
                final prompt = userPrompts[index];
                final isExpanded = _expandedUserPromptId == prompt.id;

                return _buildUserPromptItem(
                  prompt,
                  isExpanded,
                  index,
                  userPrompts.length,
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildUserPromptItem(
    UserPrompt prompt,
    bool isExpanded,
    int index,
    int totalCount,
  ) {
    final notifier = ref.read(userPromptsProvider.notifier);

    // Initialize controllers
    _userPromptNameControllers.putIfAbsent(
      prompt.id,
      () => TextEditingController(text: prompt.name),
    );
    _userPromptContentControllers.putIfAbsent(
      prompt.id,
      () => TextEditingController(text: prompt.content),
    );

    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
      alignment: Alignment.topCenter,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          border: Border.all(color: Colors.grey.withAlpha(100)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Title row: Switch + Name + Action buttons
            Row(
              children: [
                Switch(
                  value: prompt.enabled,
                  onChanged: (_) {
                    notifier.toggleEnabled(prompt.id);
                  },
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    prompt.name,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),

                // Edit button
                IconButton(
                  icon: Icon(isExpanded ? Icons.expand_less : Icons.edit),
                  onPressed: () {
                    setState(() {
                      _expandedUserPromptId = isExpanded ? null : prompt.id;
                      _editAllowTool = prompt.allowTool;
                    });
                  },
                  tooltip: L10n.of(context).commonEdit,
                ),

                // Move up button
                IconButton(
                  icon: const Icon(Icons.arrow_upward, size: 20),
                  onPressed: index > 0
                      ? () => notifier.movePrompt(prompt.id, true)
                      : null,
                ),

                // Move down button
                IconButton(
                  icon: const Icon(Icons.arrow_downward, size: 20),
                  onPressed: index < totalCount - 1
                      ? () => notifier.movePrompt(prompt.id, false)
                      : null,
                ),
              ],
            ),

            // Expanded edit area
            if (isExpanded) ...[
              const Divider(height: 16),
              _buildEditForm(prompt),
            ],
          ],
        ),
      ),
    );
  }

  Widget _allowToolSwitch(bool value, ValueChanged<bool> onChanged) {
    final l10n = L10n.of(context);
    return Material(
      type: MaterialType.transparency,
      child: SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(l10n.settingsAiUserPromptsAllowTool),
        subtitle: Text(l10n.settingsAiUserPromptsAllowToolHint),
        value: value,
        onChanged: onChanged,
      ),
    );
  }

  Widget _buildEditForm(UserPrompt prompt) {
    final notifier = ref.read(userPromptsProvider.notifier);
    final nameController = _userPromptNameControllers[prompt.id]!;
    final contentController = _userPromptContentControllers[prompt.id]!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Name input
        TextField(
          controller: nameController,
          decoration: InputDecoration(
            labelText: L10n.of(context).settingsAiUserPromptsName,
            border: const OutlineInputBorder(),
          ),
          maxLength: 50,
        ),
        const SizedBox(height: 12),

        // Content input
        TextField(
          controller: contentController,
          decoration: InputDecoration(
            labelText: L10n.of(context).settingsAiUserPromptsContent,
            border: const OutlineInputBorder(),
            alignLabelWithHint: true,
          ),
          maxLines: 8,
          minLines: 5,
          maxLength: 2000,
        ),
        _allowToolSwitch(
          _editAllowTool,
          (value) => setState(() => _editAllowTool = value),
        ),
        const SizedBox(height: 12),

        // Action buttons
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            // Delete button (uses default L10n text)
            DeleteConfirm(
              delete: () {
                notifier.deletePrompt(prompt.id);
                _userPromptNameControllers.remove(prompt.id)?.dispose();
                _userPromptContentControllers.remove(prompt.id)?.dispose();
                setState(() {
                  _expandedUserPromptId = null;
                });
              },
              useTextButton: true,
            ),

            // Save button
            TextButton(
              onPressed: () {
                final name = nameController.text.trim();
                final content = contentController.text.trim();

                if (name.isEmpty || content.isEmpty) {
                  AnxToast.show(L10n.of(context).commonInputCannotBeEmpty);
                  return;
                }

                final updatedPrompt = prompt.copyWith(
                  name: name,
                  content: content,
                  allowTool: _editAllowTool,
                );
                notifier.updatePrompt(updatedPrompt);

                setState(() {
                  _expandedUserPromptId = null;
                });

                AnxToast.show(L10n.of(context).commonSaveSuccess);
              },
              child: Text(L10n.of(context).commonSave),
            ),
          ],
        ),
      ],
    );
  }

  void _showAddPromptDialog() {
    final notifier = ref.read(userPromptsProvider.notifier);
    final nameController = TextEditingController();
    final contentController = TextEditingController();
    var allowTool = false;

    SmartDialog.show(
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).settingsAiUserPromptsAdd),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: InputDecoration(
                  labelText: L10n.of(context).settingsAiUserPromptsName,
                  border: const OutlineInputBorder(),
                ),
                maxLength: 50,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: contentController,
                decoration: InputDecoration(
                  labelText: L10n.of(context).settingsAiUserPromptsContent,
                  border: const OutlineInputBorder(),
                  alignLabelWithHint: true,
                ),
                maxLines: 8,
                minLines: 5,
                maxLength: 2000,
              ),
              StatefulBuilder(
                builder: (context, update) => _allowToolSwitch(
                  allowTool,
                  (value) => update(() => allowTool = value),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              SmartDialog.dismiss();
              nameController.dispose();
              contentController.dispose();
            },
            child: Text(L10n.of(context).commonCancel),
          ),
          TextButton(
            onPressed: () {
              final name = nameController.text.trim();
              final content = contentController.text.trim();

              if (name.isEmpty || content.isEmpty) {
                AnxToast.show(L10n.of(context).commonInputCannotBeEmpty);
                return;
              }

              notifier.addPrompt(
                name: name,
                content: content,
                allowTool: allowTool,
              );

              SmartDialog.dismiss();
              nameController.dispose();
              contentController.dispose();

              AnxToast.show(L10n.of(context).commonAddSuccess);
            },
            child: Text(L10n.of(context).commonConfirm),
          ),
        ],
      ),
    );
  }
}

class AiScenarioSettingsPage extends ConsumerStatefulWidget {
  const AiScenarioSettingsPage({super.key});

  @override
  ConsumerState<AiScenarioSettingsPage> createState() =>
      _AiScenarioSettingsPageState();
}

class _AiScenarioSettingsPageState
    extends ConsumerState<AiScenarioSettingsPage> {
  String _title(L10n l10n, AiScenario scenario) => switch (scenario) {
        AiScenario.chat => l10n.aiChat,
        AiScenario.title => l10n.aiTitleScene,
        AiScenario.book => l10n.askThisBook,
        AiScenario.inline => l10n.inlineCompanionAsk,
        AiScenario.summary => l10n.aiSceneSummary,
        AiScenario.translate => l10n.aiSceneTranslation,
        AiScenario.ocr => l10n.aiSceneOcr,
        AiScenario.vision => l10n.aiSceneVision,
        AiScenario.mindmap => l10n.aiToolMindmapName,
        AiScenario.cards => l10n.settingsAiPromptStudyCards,
        AiScenario.embedding => l10n.aiSceneEmbedding,
      };

  String _default(L10n l10n, AiScenario scenario) =>
      scenario == AiScenario.title
          ? l10n.aiTitleDefault
          : scenario == AiScenario.embedding
              ? l10n.aiSceneRemoteDefault
              : l10n.aiSceneGlobal;

  String? _issue(
      L10n l10n, AiScenario scenario, AiProvider? provider, String model) {
    if (provider == null) return l10n.aiSceneUnavailable;
    if (!provider.enabled) return l10n.aiSceneDisabled;
    if (!provider.availableModels.contains(model)) {
      return l10n.aiSceneUnavailable;
    }
    if (scenario == AiScenario.embedding &&
        !const {AiProtocol.openai, AiProtocol.responses}
            .contains(provider.protocolFor(model))) {
      return l10n.aiSceneIncompatible;
    }
    if (!provider.hasValidKey) return l10n.settingsAiProviderNoValidKeys;
    if (provider.url.trim().isEmpty) return l10n.aiCatalogMissing;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final providers = ref.watch(aiProvidersProvider);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.aiSceneRoutingTitle)),
      body: SafeArea(
        child: ListView(
          children: [
            for (final scenario in AiScenario.values)
              _tile(l10n, providers, scenario),
          ],
        ),
      ),
    );
  }

  Widget _tile(L10n l10n, List<AiProvider> providers, AiScenario scenario) {
    final route = getAiRoute(scenario);
    final remoteDefault =
        (scenario == AiScenario.embedding || scenario == AiScenario.title) &&
            route == null;
    final providerId = route?.providerId ?? Prefs().selectedAiService;
    final provider = resolveAiProvider(providers, scenario) ??
        providers.where((p) => p.id == providerId).firstOrNull;
    final model = route != null && route.model.isNotEmpty
        ? route.model
        : provider?.model.trim() ?? '';
    final issue =
        remoteDefault ? null : _issue(l10n, scenario, provider, model);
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
            if (issue != null)
              Text(issue,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            if (scenario == AiScenario.embedding) Text(l10n.aiSceneRemoteNote),
          ],
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _choose(l10n, providers, scenario, route),
      ),
      if (canSetEffort)
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _effortButton(l10n, scenario,
                remoteDefault ? null : provider?.reasoningEffort)),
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
    final options = <AiRoute, String>{
      for (final provider in providers)
        for (final model in provider.availableModels)
          if (_issue(l10n, scenario, provider, model) == null)
            AiRoute(providerId: provider.id, model: model):
                '${provider.title} · $model',
    };
    var filter = '';
    // Dismissing the picker and choosing the default have different effects.
    final selection = await showDialog<({AiRoute? route})>(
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
          title: Text(_title(l10n, scenario)),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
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
                        return choice(null, _default(l10n, scenario));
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
