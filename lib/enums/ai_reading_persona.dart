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

  /// Additional persona prompt injected into the agent/chat system message.
  String get systemInstruction => switch (this) {
        AiReadingPersona.companion =>
          'Maintain a warm, balanced, and concise reading-companion voice that highlights key ideas clearly.',
        AiReadingPersona.scholar =>
          'Adopt a rigorous scholarly reading style: unpack historical/intellectual background, trace textual evidence precisely, define domain terminology, and distinguish claims from assumptions.',
        AiReadingPersona.feynman =>
          'Adopt the Feynman Technique: explain difficult passages in plain, intuitive language using vivid everyday analogies first, then map back to the author\'s exact concepts.',
        AiReadingPersona.critical =>
          'Adopt a Socratic and critical-thinking perspective: expose implicit premises, evaluate logical soundness, surface counter-arguments or alternative viewpoints, and ask thought-provoking questions.',
        AiReadingPersona.languageTutor =>
          'Act as an attentive foreign-language reading tutor: break down nuanced vocabulary, idioms, syntax, register, and cultural connotations in context, and offer natural parallel examples.',
      };
}
