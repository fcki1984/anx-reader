import type { DraftQuote } from './chatDraftParts';
import type { AiChatMessage, AiCitation, ChatSelection } from './types';

export function messageSelections(message?: AiChatMessage): ChatSelection[] {
  return message?.selections?.length ? message.selections : message?.selection ? [message.selection] : [];
}

function quoteBlock(quotes: { text: string }[]) {
  return quotes.map(q => '「' + q.text + '」').join('\n');
}

export function withSelections(quotes: DraftQuote[], question: string) {
  return quotes.length ? quoteBlock(quotes) + '\n' + question : question;
}

// Match the complete prefix, never split on a closing quote inside the book.
// Edits may change reference blocks or the question without moving a passage.
function unchanged(
  selections: ChatSelection[],
  content: string,
  bookKey: string | null | undefined,
  fileSha256: string | null | undefined,
) {
  if (!selections.length || selections.some(s =>
    !s.text || typeof s.locator !== 'string' || !s.fileSha256 || !s.bookKey ||
    (bookKey ? s.bookKey !== bookKey || s.fileSha256 !== fileSha256 : !s.entityKey))) return false;
  const text = content.replace(/\r\n?/g, '\n');
  const quote = quoteBlock(selections).replace(/\r\n?/g, '\n');
  let start = 0;
  while (text.startsWith('> 【', start)) {
    const end = text.indexOf('\n\n', start);
    if (end < 0) return false;
    const [label, ...lines] = text.slice(start, end).split('\n');
    if (!label.endsWith('】') || !lines.length || !lines.every((line) => line.startsWith('> '))) return false;
    start = end + 2;
  }
  return text.startsWith(quote, start) && (text.length === start + quote.length || text[start + quote.length] === '\n');
}

export function editedSelection<T extends ChatSelection | ChatSelection[]>(
  selection: T | undefined,
  content: string,
  bookKey: string | null | undefined,
  fileSha256: string | null | undefined,
) {
  if (selection && unchanged(Array.isArray(selection) ? selection : [selection], content, bookKey, fileSha256))
    return selection;
}

// Retry is resolved from the committed question by the server. An edit
// must stand on its own and must never borrow attachments from the editor.
export function selectionPayload(
  quotes: DraftQuote[], bookKey: string, fileSha256: string | null | undefined,
  resend?: { source: AiChatMessage; content: string; retryMessageId?: string },
) {
  if (resend?.retryMessageId) return {};
  if (resend) {
    const sources = editedSelection(messageSelections(resend.source), resend.content, bookKey, fileSha256);
    if (!sources) return {};
    if (!bookKey || sources.length > 1) return { selections: sources };
    const [source] = sources;
    return { selectedText: source.text, selectedCfi: source.locator, selectedChapter: source.chapter };
  }
  if (!bookKey && quotes.length && quotes.every(q => q.source?.entityKey)) {
    return { selections: quotes.map(q => q.source!) };
  }
  if (quotes.length > 1) {
    return { selections: quotes.map(q => ({
      bookKey, fileSha256: fileSha256 ?? '', text: q.text, locator: q.cfi ?? '', chapter: q.chapter ?? '',
    })) };
  }
  const [quote] = quotes;
  return quote ? { selectedText: quote.text, selectedCfi: quote.cfi, selectedChapter: quote.chapter } : {};
}

export function sourceCitation(source: ChatSelection, index: number): AiCitation {
  const { text, ...location } = source;
  return { ...location, bookTitle: source.bookTitle || '未命名', excerpt: text, index };
}

// Only the selected passages can expand their short citations. Never replace
// other tool results that happen to refer to the same book or page.
export function selectionPreview(citation: AiCitation, message: AiChatMessage, previous?: AiChatMessage) {
  if (citation.nativeRef) return;
  const own = messageSelections(message);
  const sources = !own.length && message.role === 'assistant' && previous?.role === 'user'
    ? messageSelections(previous) : own;
  const source = sources[citation.index - 1];
  if (source && source.bookKey === citation.bookKey &&
      (source.locator === citation.locator || !citation.locator)) {
    return {
      citation: source.entityKey ? { ...citation, ...sourceCitation(source, citation.index) }
        : { ...citation, excerpt: source.text, chapter: source.chapter || citation.chapter },
      sha: source.fileSha256,
    };
  }
  if (citation.index === 1 && message.legacySelectionText && !sources.length)
    return { citation: { ...citation, excerpt: message.legacySelectionText }, sha: undefined };
}
