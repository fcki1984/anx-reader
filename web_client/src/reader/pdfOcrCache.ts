import { requestJson } from '../api/client';
import type { CloudBook } from '../api/types';
import type { PdfRegionAnchor } from './locators';
import type { OcrPage } from './PdfOcr';

export type Job = {
  pages: number[];
  engine: string;
  total: number;
  area?: PdfRegionAnchor;
  failed?: boolean;
  preferOcr?: boolean;
  batch?: boolean;
  scope?: string;
};
export type OcrWork = { revision: string; job?: Job; preferOcr?: boolean; textRevision?: string };
export type OcrManifest = OcrWork & {
  pages: { page: number; revision: string; partial?: boolean; empty?: boolean }[];
  protectedPages?: number[];
};
export type OcrReceipt = { work: OcrWork } & ({ skipped: true; kept?: boolean } | (OcrPage & { skipped?: false }));

// The manifest accompanies the usual per-book correction lookup. Fetch
// recognized text only for actual pages, never as part of the app snapshot.
type Edition = Pick<CloudBook, 'bookKey' | 'fileSha256'>;
export const cacheScope = (book: Edition) =>
  '/api/pdf/' + encodeURIComponent(book.bookKey) + '/recognition?sha=' + encodeURIComponent(book.fileSha256 ?? '');

export function readCache(scope: string, page: number, revision: string) {
  const [base, query] = scope.split('?');
  return requestJson<OcrPage>(base + '/' + page + '?' + query + '&revision=' + encodeURIComponent(revision));
}

export function changeJob(scope: string, revision: string, job: Job | null) {
  return requestJson<OcrWork>(scope, {
    method: 'PUT',
    body: JSON.stringify({ revision, job }),
  });
}

export function clearCache(scope: string, revision: string, page?: number) {
  return requestJson<OcrWork>(scope, {
    method: 'DELETE',
    body: JSON.stringify({ revision, page, confirm: true }),
  });
}

export async function cacheInventory() {
  const data = await requestJson<{
    books: { bookKey: string; sha: string; title: string; pages: number; bytes: number; revision: string }[];
  }>('/api/pdf/recognition');
  return data.books.map(({ bookKey, sha, ...summary }) => ({
    ...summary, scope: cacheScope({ bookKey, fileSha256: sha }),
  }));
}
