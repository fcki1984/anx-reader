import type { AiChatMessage, AiCitation, ChatSelection } from './types';

// The composer prepends complete citation blocks before the selected text.
// Edits may change those blocks or the question without moving the passage.
export function editedSelection(
  selection: ChatSelection | undefined,
  content: string,
  bookKey: string | null | undefined,
  fileSha256: string | null | undefined,
): ChatSelection | undefined {
  if (
    !selection?.text ||
    typeof selection.locator !== 'string' ||
    !fileSha256 ||
    !bookKey ||
    selection.bookKey !== bookKey ||
    selection.fileSha256 !== fileSha256
  )
    return;
  const text = content.replace(/\r\n?/g, '\n');
  const quote = '「' + selection.text.replace(/\r\n?/g, '\n') + '」';
  let start = 0;
  while (text.startsWith('> 【', start)) {
    const end = text.indexOf('\n\n', start);
    if (end < 0) return;
    const [label, ...lines] = text.slice(start, end).split('\n');
    if (!label.endsWith('】') || !lines.length || !lines.every((line) => line.startsWith('> '))) return;
    start = end + 2;
  }
  if (text.startsWith(quote, start) && (text.length === start + quote.length || text[start + quote.length] === '\n'))
    return selection;
}

// Only the selected passage can expand a short citation. Never replace
// other tool results that happen to refer to the same book or page.
export function selectionPreview(citation: AiCitation, message: AiChatMessage, previous?: AiChatMessage) {
  if (citation.index !== 1 || citation.nativeRef) return;
  const source = message.selection ?? (message.role === 'assistant' && previous?.role === 'user'
    ? previous.selection : undefined);
  if (source && source.bookKey === citation.bookKey &&
      (source.locator === citation.locator || !citation.locator)) {
    return {
      citation: { ...citation, excerpt: source.text, chapter: source.chapter || citation.chapter },
      sha: source.fileSha256,
    };
  }
  if (message.legacySelectionText && !source)
    return { citation: { ...citation, excerpt: message.legacySelectionText }, sha: undefined };
}
