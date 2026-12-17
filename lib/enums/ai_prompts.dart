enum AiPrompts {
  test,
  ocr,
}

extension AiPromptsJson on AiPrompts {
  String getPrompt() {
    switch (this) {
      case AiPrompts.test:
        return '''
Write a concise and friendly self-introduction. Use the language code: {{language_locale}}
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
    }
  }
}
