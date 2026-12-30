import type { QueryClient } from '@tanstack/react-query';
import type { CloudBook } from './types';

export const readingUpdateEvent = 'anx:reading-update';

type Position = Pick<
  CloudBook,
  'progressHlc' | 'readingPercentage' | 'lastReadPosition' | 'progressUpdateTimeIso'
>;
type ReadingPatch = {
  progress?: Position & { serverSeq: number };
  progressFile?: string | null;
  lastReadAtIso?: string;
  time?: { seq: number; totalReadingSeconds: number };
};
type Books = { books: CloudBook[]; latestSeq: number };
export type ReadingUpdate = { key: string; scope: string; statistics: boolean };

function instant(value: unknown) {
  return typeof value === 'string' && /(?:Z|[+-]\d\d:?\d\d)$/i.test(value) ? Date.parse(value) : NaN;
}

function later(a: string | null | undefined, b: unknown) {
  const prior = instant(a),
    next = instant(b);
  return typeof b === 'string' && Number.isFinite(next) && (!Number.isFinite(prior) || next > prior) ? b : a;
}

// The same projection is used for list responses, single-book responses and
// the query cache. A GET started before a write may finish after its receipt.
export function readingState(scope: () => string | undefined) {
  const receipts = new Map<string, ReadingPatch>();
  if (typeof window !== 'undefined') window.addEventListener('anx:cloud-paused', () => receipts.clear());

  function notify(key: string, statistics = false) {
    const current = scope();
    if (current)
      window.dispatchEvent(
        new CustomEvent<ReadingUpdate>(readingUpdateEvent, {
          detail: { key, scope: current, statistics },
        }),
      );
  }

  function confirm(key: string, data: Partial<CloudBook> & { seq?: number }) {
    const current = scope();
    if (!current) return;
    const id = current + ':' + key;
    const patch = receipts.get(id) ?? {};
    const seq = data.serverSeq ?? data.seq ?? 0;
    patch.lastReadAtIso = later(patch.lastReadAtIso, data.lastReadAtIso) ?? undefined;
    if (
      data.progressHlc &&
      typeof data.lastReadPosition === 'string' &&
      Number.isFinite(data.readingPercentage) &&
      seq >= (patch.progress?.serverSeq ?? 0)
    ) {
      patch.progressFile = data.fileSha256;
      patch.progress = {
        serverSeq: seq,
        lastReadPosition: data.lastReadPosition,
        readingPercentage: data.readingPercentage!,
        progressHlc: data.progressHlc,
        progressUpdateTimeIso: data.progressUpdateTimeIso ?? '',
      };
    }
    // A write and its SSE echo may arrive in either order. The same receipt
    // must not start a second statistics refresh.
    const statistics =
      Number.isFinite(data.totalReadingSeconds) && data.seq != null && seq > (patch.time?.seq ?? -1);
    if (statistics) patch.time = { seq, totalReadingSeconds: data.totalReadingSeconds! };
    receipts.set(id, patch);
    notify(key, statistics);
  }

  function view() {
    const current = scope();
    return (book: CloudBook, key = book.bookKey, latestSeq = book.latestSeq ?? 0): CloudBook => {
      if (!current || current !== scope() || book.isDeleted) return book;
      const receipt = receipts.get(current + ':' + key);
      if (!receipt) return book;
      const next = { ...book };
      const progress = receipt?.progress;
      // A newer position may arrive before the metadata for its replacement.
      if (progress && progress.serverSeq >= (book.serverSeq ?? 0) &&
          (!receipt.progressFile || !book.fileSha256 || receipt.progressFile === book.fileSha256)) {
        Object.assign(next, progress);
        if (!progress.progressUpdateTimeIso) next.progressUpdateTimeIso = book.progressUpdateTimeIso;
      }
      if (receipt?.time && receipt.time.seq >= latestSeq)
        next.totalReadingSeconds = receipt.time.totalReadingSeconds;
      const known =
        book.lastReadAtIso ||
        ((book.lastReadPosition || book.readingPercentage > 0) &&
        Number.isFinite(instant(book.progressUpdateTimeIso))
          ? book.progressUpdateTimeIso
          : undefined);
      const recent = later(known, receipt.lastReadAtIso);
      if (recent) next.lastReadAtIso = recent;
      return next;
    };
  }

  function patchQueries(client: QueryClient, update: ReadingUpdate) {
    if (update.scope !== scope()) return;
    const project = view();
    client.setQueriesData<CloudBook>(
      { queryKey: ['book', update.key], exact: true },
      (book) => book && project(book),
    );
    client.setQueriesData<Books>({ queryKey: ['books'] }, (list) => {
      if (!list?.books) return;
      const index = list.books.findIndex((b) => b.bookKey === update.key);
      if (index < 0) return;
      const books = list.books.slice();
      books[index] = project(books[index], update.key, list.latestSeq);
      return { ...list, books };
    });
    if (update.statistics)
      void client.invalidateQueries({ queryKey: ['statistics'] }, { cancelRefetch: false });
  }
  async function settleTime(
    client: QueryClient,
    key: string,
    receipt?: { seq: number; totalReadingSeconds?: number },
  ) {
    if (receipt && Number.isFinite(receipt.totalReadingSeconds)) {
      confirm(key, receipt);
      return;
    }
    // A rejected manual edit or a legacy response lacks an authoritative
    // total. Recheck that book and its statistics without reloading the shelf.
    await Promise.all([
      client.invalidateQueries({ queryKey: ['statistics'] }, { cancelRefetch: false }),
      client.invalidateQueries({ queryKey: ['book', key] }, { cancelRefetch: false }),
      client.invalidateQueries({ queryKey: ['books'], refetchType: 'none' }),
    ]);
  }
  return { scope, view, confirm, notify, patchQueries, settleTime };
}
