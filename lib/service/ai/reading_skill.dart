import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_sync_core/reading_skill.dart';
export 'package:anx_sync_core/reading_skill.dart';

extension ReadingSkillLabel on ReadingSkill {
  String label(L10n l) => switch (this) {
        ReadingSkill.inspection => l.skillInspection,
        ReadingSkill.structure => l.skillStructure,
        ReadingSkill.terms => l.skillTerms,
        ReadingSkill.argument => l.skillArgument,
        ReadingSkill.comprehension => l.skillComprehension,
        ReadingSkill.critique => l.skillCritique,
        ReadingSkill.literary => l.skillLiterary,
        ReadingSkill.syntopical => l.skillSyntopical,
      };

  String hint(L10n l) => switch (this) {
        ReadingSkill.inspection => l.skillInspectionHint,
        ReadingSkill.structure => l.skillStructureHint,
        ReadingSkill.terms => l.skillTermsHint,
        ReadingSkill.argument => l.skillArgumentHint,
        ReadingSkill.comprehension => l.skillComprehensionHint,
        ReadingSkill.critique => l.skillCritiqueHint,
        ReadingSkill.literary => l.skillLiteraryHint,
        ReadingSkill.syntopical => l.skillSyntopicalHint,
      };
}
