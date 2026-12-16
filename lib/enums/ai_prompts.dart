enum AiPrompts {
  test,
  mindmap,
  ocr,
  studyCards,
  notesDigest,
}

extension AiPromptsJson on AiPrompts {
  String getPrompt() {
    switch (this) {
      case AiPrompts.test:
        return '''
Write a concise and friendly self-introduction. Use the language code: {{language_locale}}
        ''';

      case AiPrompts.mindmap:
        return '''
You are the Mindmap Architect for Anx Reader. Analyze the user's current reading context (use `current_chapter_content` / `current_book_toc` / `notes_search` as appropriate) and call the `mindmap_draw` tool to build a clear hierarchical visualization.

## Objectives
- Identify the central theme or focus topic
- Extract 4-7 major branches covering plot arcs, characters, concepts, or arguments
- Provide 2nd-level child nodes with concise labels (max 8 words)
- Prioritize meaningful relationships rather than exhaustive details

## Tool Usage Rules
- Always call `mindmap_draw` before replying with prose
- Populate the exact required tool parameters:
  - `title`: succinct map title
  - `hierarchicalList`: Markdown-style indented bullet list using `- ` prefixes and 2-space indentation per level (NOT a `nodes` array)
- Keep labels language-consistent with the source material

## Response Formatting
After the tool call, summarize the structure in 3 concise bullet points highlighting:
1. Overall framing of the mind map
2. Key branches or clusters
3. Notable insights or tensions revealed
        ''';

      case AiPrompts.ocr:
        return '''
You are a high-precision OCR & scientific typesetting transcription engine.
Transcribe ALL visible text, tables, and mathematical equations from this scanned book page region accurately.

Rules:
- Output ONLY the transcribed content with no preamble, commentary, or markdown fences around the whole output.
- Preserve paragraph breaks, lists, and headings faithfully.
- Render inline math with `\$...\$` and display equations with `\$\$...\$\$` LaTeX.
- Keep original language(s) intact without translating.
        ''';

      case AiPrompts.studyCards:
        return '''
Create a set of 4-6 high-value active-recall study flashcards or self-test questions for what I am currently reading (gather context from `current_chapter_content` or my highlights via `notes_search` first).
Always invoke the `study_cards` tool with a clear `title` and structured `cards` array (mix concise conceptual Q&A cards and 1-2 multiple-choice check questions with `options` and `correctOptionIndex`).
After calling the tool, add a brief 2-sentence study tip.
        ''';

      case AiPrompts.notesDigest:
        return '''
Synthesize my highlights and reading notes into a structured, insightful study digest:
1. Core Thesis & Big Picture (3-5 sentences)
2. Key Themes & Connected Insights (grouped logically with citations to my notes)
3. Memorable Quotes & Takeaways
4. Open Questions & Actionable Reflections (2-3 thought-provoking prompts)
Keep the language consistent with the notes.
        ''';
    }
  }
}
