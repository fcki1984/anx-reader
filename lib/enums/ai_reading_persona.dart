import 'package:anx_sync_core/reading_roles.dart';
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
  String get systemInstruction => readingRoles[code]!;
}
