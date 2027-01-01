import { api } from '../api/client';

export type SelectionContext = string | { before: string; after: string };

// PDF pages and EPUB ranges can include the selection in the context. Keep
// its exact text in one place, preserving which side each neighbour was on.
export async function explainText(text: string, bookKey: string, context?: SelectionContext): Promise<string> {
  if (typeof context !== 'string') return (await api.explainSelection(text, bookKey, context)).explanation;
  const full = context?.replace(/\s+/gu, ' ').trim() ?? '';
  const selected = text.replace(/\s+/gu, ' ').trim();
  const start = selected ? full.indexOf(selected) : -1;
  const surrounding = start < 0 ? context : {
    before: full.slice(0, start).trim(),
    after: full.slice(start + selected.length).trim(),
  };
  const result = await api.explainSelection(text, bookKey, surrounding);
  return result.explanation;
}
