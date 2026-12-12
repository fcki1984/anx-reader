import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_quick_prompt_chip.dart';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

/// Unified quick prompt chips shared across Home AI Page, EPUB Reader, and PDF
/// Reader so all surfaces enjoy the exact same AI reading capabilities.
List<AiQuickPromptChip> buildDefaultAiQuickPromptChips(BuildContext context) {
  final l10n = L10n.of(context);
  final List<UserPrompt> userPrompts = Prefs().userPrompts;

  return [
    AiQuickPromptChip(
      icon: EvaIcons.book,
      label: l10n.settingsAiPromptSummaryTheChapter,
      prompt: generatePromptSummaryTheChapter().buildString(),
      scenario: AiScenario.summary,
    ),
    AiQuickPromptChip(
      icon: Icons.menu_book_rounded,
      label: l10n.settingsAiPromptSummaryTheBook,
      prompt: generatePromptSummaryTheBook().buildString(),
      scenario: AiScenario.summary,
    ),
    AiQuickPromptChip(
      icon: Icons.account_tree_outlined,
      label: l10n.settingsAiPromptMindmap,
      prompt: generatePromptMindmap().buildString(),
      scenario: AiScenario.mindmap,
    ),
    AiQuickPromptChip(
      icon: Icons.style_outlined,
      label: l10n.aiActionGenerateCards,
      prompt: generatePromptStudyCards().buildString(),
      scenario: AiScenario.cards,
    ),
    if (Prefs().isAiToolEnabled('notes_search') &&
        Prefs().isAiToolEnabled('current_notes_digest'))
      AiQuickPromptChip(
        icon: Icons.summarize_outlined,
        label: l10n.aiToolCurrentNotesDigestName,
        scenario: AiScenario.summary,
        organizeCurrentNotes: true,
        prompt: l10n.aiToolCurrentNotesDigestName,
      ),
    ...userPrompts.where((prompt) => prompt.enabled).map(
          (prompt) => AiQuickPromptChip(
            icon: Icons.person_outline,
            label: prompt.name,
            prompt: prompt.content,
          ),
        ),
  ];
}
