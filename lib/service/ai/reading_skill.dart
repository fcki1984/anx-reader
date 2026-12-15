import 'package:anx_reader/l10n/generated/L10n.dart';

/// Stateless procedures, shared across books. No reader data or persistence.
enum ReadingSkill {
  philosophy(
      "Fix the author's sense of the contested term by contrasting two uses. Reconstruct the claim, reasons and hidden premise. Test it with one counterexample and identify what would answer the objection."),
  literature(
      "Locate the scene and whose voice is heard. Compare a character's words with an action or silence. Offer a plausible competing interpretation and name the textual detail that would decide between them."),
  poetry(
      "Read an image, sound or repeated word in context. Trace a shift in rhythm or viewpoint across the passage. Show how a different reading would change the emotion without forcing a single symbolic meaning."),
  history(
      "Order the events and locate each source in time. Separate contemporary testimony, material traces and retrospective accounts. Compare two causes and ask what evidence could tell them apart."),
  biography(
      "Reconnect the episode to the choices available at that time. Separate later recollection, the biographer's interpretation and documented action. Check whose perspective may be missing."),
  society(
      "Identify the unit of analysis and who was observed. Connect one everyday practice to a proposed institution or mechanism. Ask which other group or context would challenge the generalization."),
  psychology(
      "Name the construct and how it was measured. Compare an observation with the proposed mechanism, a confound and the sample limits. Keep descriptions separate from personal diagnosis."),
  economics(
      "Identify agents, incentives, time horizon and assumptions held constant. Walk through one change and its trade-offs. Distinguish model predictions from observed evidence and explain a failure condition."),
  politics(
      "Separate normative aims from claims about how institutions work. Map decision power, incentives and who bears a cost. Compare the proposed outcome with one realistic alternative."),
  law("Identify jurisdiction, period, legal issue and source of authority. Separate rule, material facts, application and exceptions. Vary one fact to clarify how the author's reasoning depends on it."),
  science(
      "Move from the phenomenon to a testable model. Identify variables, units, controls and observations. Derive a prediction, compare it with the evidence and state where the approximation fails."),
  mathematics(
      "Unpack symbols, quantifiers and assumptions. Work a minimal example, justify the first non-obvious step and test an edge case. Keep proof distinct from illustration or statistical evidence."),
  technology(
      "Trace a small input through the described system. Identify intermediate state, constraints and expected output. Show a boundary case and the design trade-off it exposes. Respect the book's version."),
  art("Start with an observable formal detail such as composition, rhythm or material. Relate it to the period or medium. Compare interpretations and indicate which observations support each."),
  religion(
      "Locate the passage within its tradition, audience and genre. Distinguish the primary text from later commentary. Explain a symbol in its local context and acknowledge alternative traditions."),
  medicine(
      "Identify the population, intervention or exposure, comparator and measured outcome. Explain absolute risk and uncertainty when data allow. Keep the text's evidence distinct from individual care decisions."),
  business(
      "Identify the decision, constraints and success metric. Look for comparison cases or survivorship bias. Ask whether the proposed mechanism would transfer to a smaller or different organization."),
  practice(
      "Identify the intended result, prerequisites and first reversible action. Give one small exercise, a way to check it, and how to adjust if the exercise fails."),
  education(
      "Identify the learner, target ability and learning setting. Show a worked example, a likely misconception and a simple check for transfer. Separate the author's teaching advice from its evidence."),
  language(
      "Use the phrase in its sentence, identify grammar and register, and compare two possible readings or translations. Explain which nearby detail changes the choice and preserve ambiguity when needed.");

  const ReadingSkill(this.procedure);
  final String procedure;
  String label(L10n l) => switch (this) {
        philosophy => l.genrePhilosophy,
        literature => l.genreLiterature,
        poetry => l.genrePoetry,
        history => l.genreHistory,
        biography => l.genreBiography,
        society => l.genreSociety,
        psychology => l.genrePsychology,
        economics => l.genreEconomics,
        politics => l.genrePolitics,
        law => l.genreLaw,
        science => l.genreScience,
        mathematics => l.genreMathematics,
        technology => l.genreTechnology,
        art => l.genreArt,
        religion => l.genreReligion,
        medicine => l.genreMedicine,
        business => l.genreBusiness,
        practice => l.genrePractice,
        education => l.genreEducation,
        language => l.genreLanguage,
      };
}
