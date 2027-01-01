import { useEffect, useRef, useSyncExternalStore } from 'react';
import { ApiError } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { pushDraft, reviewSnapshot, type ProofContext, type ReviewRow } from './pdfReview';

// Only edits in flight live in memory. A fresh reader always starts with the
// server snapshot. Serialize writes so rapid typing and then switching pages
// cannot race the receipt for the previous keystroke.
export class ReviewQueue {
  private snapshot = {
    rows: new Map<number, ReviewRow>(),
    ready: false,
    waiting: false,
    unconfirmed: [] as number[],
    error: '',
  };
  private waiting = new Map<number, ReviewRow>();
  private writing?: Promise<boolean>;
  private blocked = new Map<number, string>();
  private timer?: ReturnType<typeof setTimeout>;
  private listeners = new Set<() => void>();
  private epoch = connectionEpoch();
  private loading = 0;
  active = true;
  constructor(readonly context: ProofContext) {}
  subscribe = (fn: () => void) => {
    this.listeners.add(fn);
    return () => {
      this.listeners.delete(fn);
    };
  };
  get = () => this.snapshot;
  live = () => this.active && this.epoch === connectionEpoch() && cloudAvailable();
  private notify(patch: Partial<typeof this.snapshot>) {
    this.snapshot = {
      ...this.snapshot,
      ...patch,
      waiting: !!this.waiting.size,
      unconfirmed: [...this.waiting.keys()],
    };
    for (const fn of this.listeners) fn();
  }
  async load(discard = false) {
    if (this.writing || (!discard && this.waiting.size)) return false;
    const generation = ++this.loading;
    this.notify({ ready: false });
    try {
      const rows = await reviewSnapshot(this.context);
      if (!this.live() || generation !== this.loading) return false;
      if (discard) {
        this.waiting.clear();
        this.blocked.clear();
      }
      this.notify({ rows, ready: true, error: '' });
      return true;
    } catch {
      if (this.live() && generation === this.loading)
        this.notify({ error: '未能读取校对记录，请重新读取云端版本。' });
      return false;
    }
  }
  receive(row: ReviewRow) {
    const rows = new Map(this.snapshot.rows);
    rows.set(row.page, row);
    this.notify({ rows });
  }
  edit(row: ReviewRow) {
    if (!this.live() || !this.snapshot.ready) return;
    this.waiting.set(row.page, row);
    this.receive(row);
    clearTimeout(this.timer);
    if (!this.snapshot.error || this.blocked.size) this.timer = setTimeout(() => void this.flush(false), 240);
  }
  private async drain() {
    if (!this.blocked.size) this.notify({ error: '' });
    while (this.waiting.size && this.live()) {
      // A stale tab on page 2 must not discard edits to pages 3 and 4 when
      // the user reloads to resolve it. Only retry blocked writes explicitly.
      const write = [...this.waiting].find(([page]) => !this.blocked.has(page));
      if (!write) break;
      const [page, sent] = write;
      try {
        const response = await pushDraft(this.context, sent);
        if (!this.live()) return false;
        const latest = this.waiting.get(page);
        if (!latest || latest === sent) {
          this.waiting.delete(page);
          this.receive(response);
        } else {
          const next = { ...latest, revision: response.revision };
          this.waiting.set(page, next);
          this.receive(next);
        }
      } catch (error) {
        if (!this.live()) return false;
        if (error instanceof ApiError && ['changed_review', 'invalid_review', 'page_too_large'].includes(error.code)) {
          this.blocked.set(page, error.message);
          continue;
        }
        this.notify({
          error:
            error instanceof Error && !(error instanceof TypeError)
              ? error.message
              : '云端没有确认草稿。请先核对，勿直接退出。',
        });
        return false;
      }
    }
    if (this.blocked.size) {
      this.notify({ error: this.blocked.values().next().value! });
      return false;
    }
    return this.live();
  }
  async flush(retry = true): Promise<boolean> {
    clearTimeout(this.timer);
    if (!this.live()) return false;
    if (this.writing) return this.writing;
    if (!this.waiting.size) return true;
    if (retry) this.blocked.clear();
    this.writing = this.drain().finally(() => {
      this.writing = undefined;
    });
    return this.writing;
  }
  close() {
    this.active = false;
    ++this.loading;
    clearTimeout(this.timer);
  }
}

export function useReviewQueue(context: ProofContext) {
  const ref = useRef<ReviewQueue | null>(null);
  const queue = (ref.current ??= new ReviewQueue(context));
  const snapshot = useSyncExternalStore(queue.subscribe, queue.get);
  useEffect(() => {
    queue.active = true;
    void queue.load();
    const before = (e: BeforeUnloadEvent) => {
      if (queue.get().waiting) {
        e.preventDefault();
        e.returnValue = true;
      }
    };
    window.addEventListener('beforeunload', before);
    return () => {
      queue.close();
      window.removeEventListener('beforeunload', before);
    };
  }, [queue]);
  return { queue, ...snapshot };
}
