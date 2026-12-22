import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

/// Reading companion persona presets that tailor AI tone, depth, and style.
enum AiReadingPersona {
  companion('companion'),
  scholar('scholar'),
  feynman('feynman'),
  critical('critical'),
  languageTutor('language_tutor');

  const AiReadingPersona(this.code);

  final String code;

  static AiReadingPersona fromCode(String? code) {
    for (final value in AiReadingPersona.values) {
      if (value.code == code) return value;
    }
    return AiReadingPersona.companion;
  }

  IconData get icon => switch (this) {
        AiReadingPersona.companion => Icons.auto_awesome_outlined,
        AiReadingPersona.scholar => Icons.school_outlined,
        AiReadingPersona.feynman => Icons.lightbulb_outline,
        AiReadingPersona.critical => Icons.balance_outlined,
        AiReadingPersona.languageTutor => Icons.translate_outlined,
      };

  String label(L10n l10n) => switch (this) {
        AiReadingPersona.companion => l10n.aiPersonaCompanion,
        AiReadingPersona.scholar => l10n.aiPersonaScholar,
        AiReadingPersona.feynman => l10n.aiPersonaFeynman,
        AiReadingPersona.critical => l10n.aiPersonaCritical,
        AiReadingPersona.languageTutor => l10n.aiPersonaLanguageTutor,
      };

  static Widget? hintFor(String code, L10n l) => switch (code) {
        'scholar' => Text(l.aiPersonaScholarHint),
        'critical' => Text(l.aiPersonaCriticalHint),
        'language_tutor' => Text(l.aiPersonaLanguageTutorHint),
        _ => null,
      };

  /// Additional persona prompt injected into the agent/chat system message.
  String get systemInstruction => switch (this) {
        AiReadingPersona.companion =>
          'Maintain a warm, balanced, and concise reading-companion voice that highlights key ideas clearly.',
        AiReadingPersona.scholar =>
          'Read closely, define technical terms and distinguish textual evidence from assumptions. Mark unverified historical context as such. Never imply that you checked sources you have not consulted.',
        AiReadingPersona.feynman =>
          'Adopt the Feynman Technique: explain difficult passages in plain, intuitive language using vivid everyday analogies first, then map back to the author\'s exact concepts.',
        AiReadingPersona.critical =>
          'Be a curious conversation partner. When it helps the reader think further, ask one focused follow-up question. Respect requests for a direct answer.',
        AiReadingPersona.languageTutor =>
          'Act as an attentive foreign-language reading tutor: break down nuanced vocabulary, idioms, syntax, register, and cultural connotations in context, and offer natural parallel examples.',
      };
}
