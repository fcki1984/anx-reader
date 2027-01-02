// The server already accepts eight in-flight parts per job. Share that budget
// across files instead of opening a separate pool for every book in a batch.
export const maxParallelParts = 8;
const sampleMs = 1000;
const initialParts = 2;

type Waiter = {
  owner: object;
  wake: () => void;
  fail: (cause: unknown) => void;
};

// Measure new payload bytes only. Neither hashing nor a restored receipt is
// an upload. Display the recent aggregate instead of a whole-batch average.
export class TransferRate {
  private samples: { time: number; bytes: number }[] = [];
  private total = 0;

  reset() {
    this.samples = [];
    this.total = 0;
  }

  update(delta = 0, now = performance.now()) {
    const last = this.samples.at(-1);
    if (last && now - last.time >= 4000) this.reset();
    this.total += Math.max(0, delta);
    const samples = this.samples;
    if (delta > 0 || !samples.length) samples.push({ time: now, bytes: this.total });
    while (samples.length > 1 && samples[1].time <= now - 4000) samples.shift();
    const first = samples[0];
    const elapsed = now - first.time;
    return elapsed >= 250 ? ((this.total - first.bytes) * 1000) / elapsed : 0;
  }
}

// Probe one extra stream at a time using aggregate browser upload progress,
// even if a large part takes minutes to finish. A lower target never kills a
// request that is already sending. Wait for a slot to drain naturally.
export class UploadScheduler {
  private readonly queue: Waiter[] = [];
  private readonly active = new Map<object, number>();
  private busy = 0;
  private limit = initialParts;
  private bytes = 0;
  private since = 0;
  private baseline = 0;
  private nextProbe = 0;

  private restartWindow(now: number) {
    this.since = now;
    this.bytes = 0;
  }

  private progress(delta: number) {
    const now = performance.now();
    // There is nothing to learn from the tail of a file or a paused queue.
    if (this.busy !== this.limit || !this.queue.length) {
      this.restartWindow(now);
      return;
    }
    this.bytes += delta;
    const elapsed = now - this.since;
    if (!this.bytes || elapsed < sampleMs || now < this.nextProbe) return;
    const rate = this.bytes / elapsed;
    this.restartWindow(now);
    if (this.baseline && rate <= this.baseline * 1.08) {
      this.limit = Math.max(initialParts, this.limit - 1);
      this.baseline = 0;
      this.nextProbe = now + 5 * sampleMs;
    } else if (this.limit < maxParallelParts) {
      this.baseline = rate;
      this.limit++;
      this.drain();
    } else {
      this.baseline = rate * 0.75;
    }
  }

  private drain() {
    const running = (w: Waiter) => this.active.get(w.owner) ?? 0;
    while (this.busy < this.limit && this.queue.length) {
      // Oldest waiting request wins ties. A second book can get a turn
      // before all eight queued slices of a large comic.
      const next = this.queue.reduce((best, w) => running(w) < running(best) ? w : best);
      this.queue.splice(this.queue.indexOf(next), 1);
      this.active.set(next.owner, running(next) + 1);
      if (this.busy === 0) this.restartWindow(performance.now());
      this.busy++;
      next.wake();
    }
  }

  // Reject queued work immediately on a session change. It must not get a
  // turn while the revoked request is still unwinding in the import queue.
  rejectWaiting(error: unknown) {
    for (const job of this.queue.splice(0)) job.fail(error);
  }

  async send<T>(
    owner: object,
    signal: AbortSignal,
    operation: (report: (loaded: number) => void) => Promise<T>,
  ): Promise<T> {
    signal.throwIfAborted();
    await new Promise<void>((resolve, reject) => {
      const job = {
        owner,
        wake: () => {
          signal.removeEventListener('abort', abort);
          resolve();
        },
        fail: (cause: unknown) => {
          signal.removeEventListener('abort', abort);
          reject(cause);
        },
      };
      const abort = () => {
        this.queue.splice(this.queue.indexOf(job), 1);
        reject(signal.reason);
      };
      signal.addEventListener('abort', abort, { once: true });
      this.queue.push(job);
      this.drain();
    });
    let sent = 0;
    let live = true;
    try {
      signal.throwIfAborted();
      const result = await operation((loaded) => {
        if (!live || signal.aborted || loaded <= sent) return;
        this.progress(loaded - sent);
        sent = loaded;
      });
      // Some proxies accept the entire body before forwarding it upstream.
      // Close the sample on acknowledgement even without a new progress event.
      if (sent && !signal.aborted) this.progress(0);
      return result;
    } catch (error) {
      if (!signal.aborted) {
        this.limit = Math.max(initialParts, Math.floor(this.limit / 2));
        this.baseline = 0;
        this.nextProbe = performance.now() + 5 * sampleMs;
        this.restartWindow(performance.now());
      }
      throw error;
    } finally {
      live = false;
      const left = this.active.get(owner)! - 1;
      if (left) this.active.set(owner, left);
      else this.active.delete(owner);
      this.busy--;
      this.drain();
      if (!this.busy) {
        this.baseline = this.nextProbe = 0;
        this.limit = initialParts;
      }
    }
  }
}
