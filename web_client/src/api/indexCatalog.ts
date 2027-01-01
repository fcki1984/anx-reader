import { requestJson } from './client';
import type { PdfTextGaps, SearchIndexStatus } from './types';

export type IndexState =
  | 'current'
  | 'missing'
  | 'stale'
  | 'partial'
  | 'limited'
  | 'failed'
  | 'unavailable'
  | 'empty'
  | 'unsupported';
export type IndexKind = 'keywords' | 'semantic';
export interface IndexBook {
  bookKey: string;
  title: string;
  author: string;
  format: string;
  fileSha256: string | null;
  keywords: IndexState;
  semantic?: IndexState;
  passages: number;
  done?: number;
  total?: number;
  reason?: string;
  gapPages?: number;
  boundaryGaps?: boolean;
  ranges?: PdfTextGaps['ranges'];
}
export interface Catalog {
  selected: string;
  books: IndexBook[];
  tasks: { kind: string; atMs: number; failures: { bookKey: string; reason: string }[] }[];
}

// Settings alone requests per-book details. Never attach library titles or
// failure records to an ordinary search or the chat tool.
export const indexApi = {
  catalog: (signal?: AbortSignal) => requestJson<Catalog>('/api/search/catalog', { signal }),
  clearSemantic: (model: string, book: IndexBook) =>
    requestJson('/api/search/semantic', {
      method: 'POST',
      body: JSON.stringify({ action: 'clear', model, bookKey: book.bookKey, fileSha256: book.fileSha256 }),
    }),
  updateKeywords: (selection: Record<string, string>) =>
    requestJson<SearchIndexStatus>('/api/search/reindex', {
      method: 'POST',
      body: JSON.stringify({ background: true, selection }),
    }),
};
