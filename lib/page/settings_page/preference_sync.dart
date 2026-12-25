import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/page/settings_page/sync.dart' show cloudAccountLabel;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// AI/translation credentials keep their existing opt-in. They can still
/// appear in reviews, independently of these optional preferences.
final syncPreferenceGroups = PreferenceGroup.values
    .where((group) => group != PreferenceGroup.credentials)
    .toList(growable: false);

String preferenceGroupLabel(PreferenceGroup group, L10n t) => switch (group) {
      PreferenceGroup.narration => t.syncPreferenceNarration,
      PreferenceGroup.search => t.syncPreferenceSearch,
      PreferenceGroup.translation => t.syncPreferenceTranslation,
      PreferenceGroup.reading => t.syncPreferenceReading,
      PreferenceGroup.shelf => t.syncPreferenceShelf,
      PreferenceGroup.notes => t.syncPreferenceNotes,
      PreferenceGroup.comicPdf => t.syncPreferenceComicPdf,
      PreferenceGroup.ai => t.syncPreferenceAi,
      PreferenceGroup.books => t.syncPreferenceBooks,
      PreferenceGroup.credentials => t.syncSecretsGroup,
    };

String? _previousScope(PreferenceGroup group, L10n t) => switch (group) {
      PreferenceGroup.narration => t.syncPreferenceOldNarration,
      PreferenceGroup.translation => t.syncPreferenceOldTranslation,
      PreferenceGroup.reading => t.syncPreferenceOldReading,
      PreferenceGroup.shelf => t.syncPreferenceOldShelf,
      PreferenceGroup.ai => t.syncPreferenceOldAi,
      _ => null,
    };

class PreferenceSyncPage extends ConsumerStatefulWidget {
  const PreferenceSyncPage({super.key});

  @override
  ConsumerState<PreferenceSyncPage> createState() => _PreferenceSyncPageState();
}

class _PreferenceSyncPageState extends ConsumerState<PreferenceSyncPage> {
  bool _saving = false;

  Future<void> _change(PreferenceGroup? group, bool value) async {
    final t = L10n.of(context);
    final account = ReadingData.account;
    if (_saving || account == null) return;
    final access = PreferenceAccess.current();
    setState(() => _saving = true);
    try {
      if (group != null && access.inherited(group)) {
        // A quick account change and return must also expire this consent.
        bool expired = false;
        void check() {
          expired |= account != ReadingData.account ||
              !PreferenceAccess.current().inherited(group);
        }

        Prefs().addListener(check);
        final choice = await showDialog<bool>(
          context: context,
          builder: (context) => ListenableBuilder(
            listenable: Prefs(),
            builder: (context, _) {
              final current = !expired;
              return AlertDialog(
                scrollable: true,
                title: Text(preferenceGroupLabel(group, t)),
                content: Text(current
                    ? [
                        if (_previousScope(group, t) case final detail?) detail,
                        if (group == PreferenceGroup.narration)
                          t.syncPreferenceKeysHint,
                        t.syncPreferenceMigration,
                      ].join('\n\n')
                    : t.syncLegacyChanged),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(t.commonCancel)),
                  if (current) ...[
                    TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(t.syncPreferenceDisableGroup)),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(t.syncPreferenceEnableGroup)),
                  ]
                ],
              );
            },
          ),
        ).whenComplete(() => Prefs().removeListener(check));
        if (expired ||
            choice == null ||
            !mounted ||
            account != ReadingData.account ||
            !PreferenceAccess.current().inherited(group)) {
          return;
        }
        value = choice;
      }
      if (group == null) {
        await access.setIncludeServiceKeys(value);
      } else {
        await access.setEnabled(group, value);
      }
      if (mounted) ref.invalidate(preferenceIssuesProvider);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(account == ReadingData.account
              ? t.commonFailed
              : t.syncLegacyChanged),
        ));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(t.syncPreferenceTitle)),
      body: SafeArea(
          child: ListenableBuilder(
        listenable: Prefs(),
        builder: (context, _) {
          if (ReadingData.account == null) {
            return Padding(
                padding: const EdgeInsets.all(20),
                child: Text(t.syncLegacyChanged));
          }
          final access = PreferenceAccess.current();
          final services = access.enabled(PreferenceGroup.narration) ||
              access.enabled(PreferenceGroup.search);
          Widget tile(PreferenceGroup group) {
            final title = Text(preferenceGroupLabel(group, t));
            final key = ValueKey('preference-${group.name}');
            if (access.inherited(group)) {
              return ListTile(
                key: key,
                contentPadding: EdgeInsets.zero,
                title: title,
                subtitle: Text(t.syncPreferenceInherited),
                trailing: const Icon(Icons.indeterminate_check_box_outlined),
                onTap: _saving ? null : () => _change(group, true),
              );
            }
            return SwitchListTile.adaptive(
              key: key,
              contentPadding: EdgeInsets.zero,
              title: title,
              value: access.enabled(group),
              onChanged: _saving ? null : (value) => _change(group, value),
            );
          }

          return Center(
              child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              children: [
                Text(cloudAccountLabel(Prefs()) ?? '',
                    style: theme.textTheme.labelLarge
                        ?.copyWith(color: theme.colorScheme.primary)),
                const SizedBox(height: 4),
                Text(t.syncReadingScope, style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
                for (final group in syncPreferenceGroups) tile(group),
                const SizedBox(height: 10),
                Material(
                  color: theme.colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(16),
                  child: SwitchListTile.adaptive(
                    key: const ValueKey('preference-keys'),
                    value: access.includeServiceKeys,
                    onChanged:
                        _saving || (!services && !access.includeServiceKeys)
                            ? null
                            : (value) => _change(null, value),
                    title: Text(t.syncPreferenceServiceKeys),
                    subtitle: Text(t.syncPreferenceKeysHint),
                  ),
                ),
                const SizedBox(height: 12),
                Text(t.syncPreferenceScope, style: theme.textTheme.bodySmall),
              ],
            ),
          ));
        },
      )),
    );
  }
}

// Use the reader's existing labels in both the list and the detail page.
// Do not display serialized settings or local paths as comparison labels.
String preferenceFieldLabel(String id, L10n t) {
  if (id.startsWith('md5:') && id.length == 36) {
    return '${t.books} · ${id.substring(4, 12)}';
  }
  if (id.startsWith('provider.'))
    return '${t.settingsAiServices} · ${id.substring(9)}';
  if (id.startsWith('translation.'))
    return '${t.translationServiceConfiguration} · ${id.substring(12)}';
  if (id.startsWith(aiDefaultModelPrefix)) {
    return '${t.settingsAiProviderModel} · ${id.substring(aiDefaultModelPrefix.length)}';
  }
  if (id.startsWith('aiRoute_') || id.startsWith('aiEffort_')) {
    final scene = switch (id.split('_').last) {
      'chat' => t.aiChat,
      'inline' => t.aiSceneThought,
      'ocr' => t.aiSceneOcr,
      'translate' => t.aiSceneTranslation,
      'title' => t.aiTitleScene,
      'followUp' => t.aiFollowUpSuggestionsToggle,
      _ => t.books
    };
    return '$scene · ${id.startsWith('aiEffort_') ? t.settingsAiProviderReasoningEffort : t.settingsAiProviderModel}';
  }
  return switch (id) {
    'ttsService' => t.settingsNarrateTtsService,
    'ttsPitch' => t.ttsPitch,
    'ttsRate' => t.ttsRate,
    'ttsVoiceModel_azure' => t.settingsNarrateVoiceModel,
    'onlineTtsConfig_openai' => t.settingsNarrateOpenAiTts,
    'onlineTtsConfig_aliyun' => t.settingsNarrateAliyunTts,
    'onlineTtsConfig_azure' => t.settingsNarrateAzureTts,
    'localTavily' => t.tavilyRecipient,
    'translateService' => t.selectionTranslate,
    'translationServices' => t.translationServiceConfiguration,
    'translateFrom' => t.settingsTranslateFrom,
    'translateTo' => t.settingsTranslateTo,
    'fullTextTranslateService' => t.settingsAiPromptFullTextTranslate,
    'fullTextTranslateFrom' =>
      '${t.settingsAiPromptFullTextTranslate} · ${t.settingsTranslateFrom}',
    'fullTextTranslateTo' =>
      '${t.settingsAiPromptFullTextTranslate} · ${t.settingsTranslateTo}',
    'translationRequirements' => t.readingPageShareTemplate,
    'readStyle' => t.syncSourceStyle,
    'readTheme' => t.readingPageTheme,
    'font' => t.font,
    'bgimg' => t.paperImages,
    'bgimgFit' => t.readingPageShareBackground,
    'autoAdjustReadingTheme' => t.readingPageAutoAdjustReadingTheme,
    'pageTurnStyle' => t.pageTurningStyle,
    'pageCurlEnabled' => t.pageTurnCurl,
    'pageTurningType' || 'pageTurnMode' => t.readingPagePageTurningMethod,
    'customPageTurnConfig' => t.customPageTurnConfig,
    'swapPageTurnArea' => t.readingPageSwapPageTurnArea,
    'writingMode' => t.readingPageWritingDirection,
    'readingRules' =>
      '${t.readingPageConvertChinese} · ${t.readingPageBionicReading}',
    'textAlignment' => t.textAlignment,
    'useBookStyles' => t.useBookStyles,
    'readingInfo' => t.readingPageReadingInfo,
    'codeHighlightTheme' => t.codeHighlightTheme,
    'customCSS' => 'CSS',
    'annotationType' => t.notesFilterAnnotations,
    'annotationColor' => t.readingPageShareColor,
    'bookshelfListView' => t.uiLayout,
    'bookshelfFolderStyle' => t.settingsBookshelfFolderStyle,
    'sortField' || 'sortOrder' => t.bookshelfSort,
    'useOriginalCoverRatio' => t.settingsAdvancedUseOriginalCoverRatio,
    'showBookTitleOnDefaultCover' => t.settingsBookshelfDefaultCoverShowTitle,
    'showAuthorOnDefaultCover' => t.settingsBookshelfDefaultCoverShowAuthor,
    'openBookAnimation' => t.settingsAppearanceOpenBookAnimation,
    'statisticsDashboardTiles' => t.navBarStatistics,
    'notesLayout' => t.notesLayout,
    'notesViewSortField' || 'notesViewSortDirection' => t.bookshelfSort,
    'notesExportMergeChapters' => t.notesExportMergeChapters,
    'notesExportSortField' ||
    'notesExportSortDirection' =>
      '${t.notesPageExport} · ${t.bookshelfSort}',
    'showThoughtCounts' => t.thoughtCounts,
    'excerptShareTemplate' => t.readingPageShareTemplate,
    'excerptShareFont' => t.readingPageShareFont,
    'excerptShareColorIndex' => t.readingPageShareColor,
    'excerptShareBgimgIndex' => t.readingPageShareBackground,
    'comicDefaultMode' => t.pdfReadingDirection,
    'comicDefaultLayout' => t.comicReadingDefaults,
    'comicDefaultTrim' => t.comicTrim,
    'comicDefaultWidth' => t.comicWidth,
    'pdfConfig' => 'PDF',
    'aiReadingPersona' || 'localReadingSkill.selectedRole' => t.aiPersonaLabel,
    'aiCustomSystemPrompt' => t.aiCustomSystemPrompt,
    'userPrompts' => t.settingsAiUserPrompts,
    'aiPrompt_test' => t.settingsAiPromptTest,
    'aiPrompt_ocr' => t.settingsAiPromptOcr,
    'selectedAiService' => t.settingsAiServices,
    'aiTranslateProviderId' ||
    'aiTranslateServiceId' =>
      t.aiSceneTranslateProvider,
    'aiVisionProviderId' || 'aiVisionServiceId' => t.aiSceneOcr,
    _ => id,
  };
}

/// The provider supplies safe comparison text. Never include serialized
/// settings, option IDs, server errors or locally stored credentials.
class PreferenceReview extends StatelessWidget {
  const PreferenceReview({super.key, required this.issue, required this.busy});
  final PreferenceIssue issue;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final missing = issue.options.isEmpty;
    final sourceMissing = missing && issue.field == issue.group.name;
    final title = preferenceGroupLabel(issue.group, t);
    return Card(
      child: ListTile(
        leading: Icon(missing ? Icons.info_outline : Icons.difference_outlined),
        title: Text(title),
        subtitle: Text(issue.failed
            ? '${t.syncV2Failed} · ${t.syncV2NeedsRetry}'
            : sourceMissing
                ? '${t.syncSourcePrimaryTag} · ${t.syncSourceMissing}'
                : [
                    if (issue.field.isNotEmpty)
                      preferenceFieldLabel(issue.field, t),
                    missing
                        ? t.syncPreferenceMissing
                        : t.syncPreferenceConflict,
                  ].join('\n')),
        trailing: missing ? null : const Icon(Icons.chevron_right),
        onTap: missing || busy
            ? null
            : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                      builder: (_) => _PreferenceChoice(issue: issue)),
                ),
      ),
    );
  }
}

class _PreferenceChoice extends ConsumerStatefulWidget {
  const _PreferenceChoice({required this.issue});
  final PreferenceIssue issue;
  @override
  ConsumerState<_PreferenceChoice> createState() => _PreferenceChoiceState();
}

class _PreferenceChoiceState extends ConsumerState<_PreferenceChoice> {
  int? _choice;
  bool _saving = false;
  bool _expired = false;
  final _account = ReadingData.account;
  final _grants = PreferenceAccess.current().grants;

  @override
  void initState() {
    super.initState();
    Prefs().addListener(_checkScope);
  }

  @override
  void dispose() {
    Prefs().removeListener(_checkScope);
    super.dispose();
  }

  void _checkScope() {
    if (!_expired &&
        (_account != ReadingData.account ||
            !setEquals(_grants, PreferenceAccess.current().grants))) {
      setState(() => _expired = true);
    }
  }

  Future<void> _apply() async {
    final index = _choice;
    if (index == null || _saving || _expired) return;
    setState(() => _saving = true);
    try {
      await widget.issue.resolve(index);
      if (!mounted) return;
      ref.invalidate(preferenceIssuesProvider);
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (!mounted) return;
      ref.invalidate(preferenceIssuesProvider);
      setState(() {
        _expired = true;
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final issue = widget.issue;
    final state = ref.watch(preferenceIssuesProvider);
    final stale = _expired ||
        state.hasError ||
        (!state.isLoading && state.asData?.value.contains(issue) != true);
    final disabled = _saving || state.isLoading || stale;
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(t.syncV2PendingTab)),
      body: SafeArea(
          child: Center(
              child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
          children: [
            if (stale)
              Text(t.syncReadingStale)
            else if (state.isLoading)
              const LinearProgressIndicator()
            else ...[
              Text(preferenceGroupLabel(issue.group, t),
                  style: theme.textTheme.titleLarge),
              if (issue.field.isNotEmpty)
                Text(preferenceFieldLabel(issue.field, t)),
              const SizedBox(height: 16),
              RadioGroup<int>(
                groupValue: _choice,
                onChanged: (i) {
                  if (!disabled) setState(() => _choice = i);
                },
                child: Column(children: [
                  for (final (i, label) in issue.options.indexed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Material(
                        color: i == _choice
                            ? colors.primaryContainer
                            : colors.surface,
                        shape: RoundedRectangleBorder(
                          side: BorderSide(
                              color: i == _choice
                                  ? colors.primary
                                  : colors.outlineVariant),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: RadioListTile<int>(
                          key: ValueKey('preference-option-$i'),
                          value: i,
                          enabled: !disabled,
                          controlAffinity: ListTileControlAffinity.trailing,
                          title: Text(label),
                        ),
                      ),
                    ),
                ]),
              ),
              Text(t.syncReadingReview),
            ],
            const SizedBox(height: 24),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 12,
              runSpacing: 8,
              children: [
                TextButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    child: Text(t.thoughtReviewLater)),
                if (!stale)
                  FilledButton(
                      onPressed: disabled || _choice == null ? null : _apply,
                      child: Text(t.syncReadingChoose)),
              ],
            ),
          ],
        ),
      ))),
    );
  }
}
