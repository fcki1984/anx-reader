import 'package:anx_reader/l10n/generated/L10n.dart';

/// Task-based methods adapted from How to Read a Book. Only the short
/// applicability cue belongs in the selection catalog.
enum ReadingSkill {
  inspection(
    applies:
        'Preview an unfamiliar book, decide its relevance or where to start.',
    excludes: 'Skip for a full outline, proof of a claim or a specific fact.',
    sources:
        'Inspect the title, subtitle, contents, preface and sample openings or endings within the requested scope. Use the actual contents when available.',
    steps:
        'First name only the materials actually inspected. Identify the question the work likely addresses. Recommend one specific place to start now, explain why it fits the reader’s goal and give one question to read for.',
    check:
        'Distinguish a guess from a verified heading. If only metadata is available, make the route provisional and never invent a chapter or page.',
  ),
  structure(
    applies:
        'Explain the unity of a work, how parts fit or why they occur in this order.',
    excludes:
        'Skip for a quick starting point, a local definition or the logic of one inference.',
    sources:
        'Compare the contents with introductions, transitions and conclusions. Look for actual shifts in problem, action or point of view.',
    steps:
        'State the whole in one sentence. Group sections by their function, showing what each contributes and what the next depends on. Identify which initial problem is answered or left open.',
    check:
        'Test whether moving or removing a part would change the whole. Distinguish your grouping from the printed outline and mark gaps in coverage.',
  ),
  terms(
    applies:
        'Clarify a key concept, distinguish senses or compare the author’s use of similar words.',
    excludes:
        'Skip for bare translation, pronunciation or a dictionary lookup.',
    sources:
        'Read the sentence and nearby examples, definitions and contrasts. Search for another use of the same expression if helpful.',
    steps:
        'Propose a plain-language meaning in this passage. Contrast it with the closest competing sense. Substitute each into the sentence and show which textual detail changes the reading.',
    check:
        'Check the proposed sense against a second occurrence or a boundary case. If evidence is limited, preserve ambiguity and avoid imposing a modern definition.',
  ),
  argument(
    applies:
        'Reconstruct how the author reaches a conclusion, including an unstated premise.',
    excludes:
        'Skip for deciding whether the claim is true, a plot recap or translating a sentence.',
    sources:
        'Find the conclusion, reason markers, supporting passages and any explicit qualifications. Read adjacent paragraphs in case a reported view belongs to an opponent.',
    steps:
        'Restate the proposition in your own words. Trace the reasons in dependency order. Separate evidence, examples and implied premises. Explain the link that carries the most weight.',
    check:
        'Remove the inferred premise and see whether the conclusion follows. Mark every supplied link as an inference. Preserve the author’s scope and degree of certainty.',
  ),
  comprehension(
    applies:
        'Check a reader’s paraphrase or understanding, practice recall or explain a misconception.',
    excludes:
        'Skip for unsolicited quizzes, judging the author or finding a simple fact.',
    sources:
        'Compare the reader’s exact formulation with the relevant text, especially its qualifiers, exceptions and examples.',
    steps:
        'For self-testing, ask one focused question and wait. Do not reveal the answer, a corrected paraphrase or a leading example. If the reader asks to retry or wants only a hint, keep the answer hidden. For direct feedback, identify what is right and the smallest difference that changes the meaning. Show a correction only when requested.',
    check:
        'Accept equivalent wording. Check that the revision preserves scope, causality and uncertainty. If a necessary paraphrase or passage is missing, ask for it without grading a guess.',
  ),
  critique(
    applies:
        'Evaluate a claim, evidence, objection, counterexample or limit of an argument.',
    excludes:
        'Skip when the reader only asks what the author means or how the reasoning works.',
    sources:
        'Find the strongest version of the position, the evidence offered, qualifications and any reply to objections.',
    steps:
        'Apply this method to the current analysis only. First restate the position fairly. Distinguish missing information, false information, faulty inference and incomplete treatment. Develop the most relevant objection or counterexample. Consider the strongest reply and say what evidence might change the verdict.',
    check:
        'Test whether the objection meets the actual claim rather than a stronger substitute. Separate disagreement over facts from values. Suspend judgment if the necessary evidence is absent.',
  ),
  literary(
    applies:
        'Interpret a scene, character, image, narrative voice, rhythm or emotional effect.',
    excludes:
        'Skip for a literal plot fact, a simple quotation request or an abstract argument.',
    sources:
        'Locate the scene, speaker and viewpoint. Compare a precise word, sound, gesture, silence or recurring image with another detail in scope.',
    steps:
        'Describe what happens and how it feels before interpreting it. Trace how the selected detail or shift produces that effect. Offer another plausible reading and the textual clue that distinguishes them.',
    check:
        'Keep narrator, character and author distinct. Do not treat speculation as motive or force a single symbolic meaning. If context is missing, limit the claim to the excerpt.',
  ),
  syntopical(
    applies: 'Compare two or more works or authors around one shared question.',
    excludes:
        'Skip for the theme of a single work, unrelated summaries or a simple bibliography.',
    sources:
        'Start the answer by listing only works for which you actually have passages. Name missing works separately and never claim to have read them. Keep titles, speakers and source references separate for each work. Ask for the missing text when fewer than two works are available.',
    steps:
        'Frame a neutral question in the reader’s terms. Map each author’s vocabulary to it without erasing differences. Compare their answers, assumptions and evidence point by point. Identify a genuine dispute or a question one author does not address.',
    check:
        'Check that apparent disagreement is more than terminology. Do not invent a position for an absent source or force consensus. End with what the comparison leaves unresolved.',
  );

  const ReadingSkill({
    required this.applies,
    required this.excludes,
    required this.sources,
    required this.steps,
    required this.check,
  });
  final String applies, excludes, sources, steps, check;

  String get procedure => [
        'Use when: $applies',
        'Avoid when: $excludes',
        'Evidence: $sources',
        'Method: $steps',
        'Self-check: $check',
        'On follow-ups, apply the latest correction and scope. Recheck disputed claims against the evidence. Drop this method if the task changes.',
        'Use only available, authorized material. If evidence is missing, state the limit. Cite only actual sources. Answer the reader’s question without reciting this method.',
      ].join('\n');

  String label(L10n l) => switch (this) {
        inspection => l.skillInspection,
        structure => l.skillStructure,
        terms => l.skillTerms,
        argument => l.skillArgument,
        comprehension => l.skillComprehension,
        critique => l.skillCritique,
        literary => l.skillLiterary,
        syntopical => l.skillSyntopical,
      };

  String hint(L10n l) => switch (this) {
        inspection => l.skillInspectionHint,
        structure => l.skillStructureHint,
        terms => l.skillTermsHint,
        argument => l.skillArgumentHint,
        comprehension => l.skillComprehensionHint,
        critique => l.skillCritiqueHint,
        literary => l.skillLiteraryHint,
        syntopical => l.skillSyntopicalHint,
      };
}
