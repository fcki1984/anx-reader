import { cloudAvailable, connectionEpoch, reportConnectionLoss } from './cloudConnection';
import type { CloudBook, CloudNote } from './types';

type Kind = 'progress' | 'opened' | 'reading-time' | 'notes' | 'edit' | 'delete' | 'remove-mark';
export interface ReadingWrite {
  kind: Kind;
  key: string;
  body?: Record<string, unknown>;
  base?: number;
  original?: CloudNote;
}
interface ProgressReceipt {
  fileSha256?: string | null;
  serverSeq?: number;
  title?: string;
  lastReadPosition: string;
  readingPercentage: number;
  progressHlc: string;
}
export interface Pending extends ReadingWrite {
  conflict?: ProgressReceipt;
  interrupted?: boolean;
  notBefore?: number;
  id: string;
  created: number;
}
type Sender = (url: string, init: RequestInit) => Promise<unknown>;
type Position = Pick<ProgressReceipt, 'lastReadPosition' | 'readingPercentage' | 'fileSha256'>;

// Older servers and progress-only events may omit the digest.
const otherEdition = (a: unknown, b: unknown) => !!a && !!b && a !== b;

export function operationId() {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (n) => n.toString(16).padStart(2, '0')).join(
    '',
  );
}
export const readingTab = operationId();
export const interruptReadingEvent = 'anx:interrupt-reading';
export const inspectProgressEvent = 'anx:inspect-progress';
export const resolvedProgressEvent = 'anx:resolved-progress';
export const noteReceiptEvent = 'anx:note-receipt';
export const outboxEvent = 'anx:reading-outbox';

// Both ordinary HTTP writes and a completed AI stream can confirm a new note.
export function notifyNoteReceipt(item: ReadingWrite, note: CloudNote) {
  window.dispatchEvent(new CustomEvent(noteReceiptEvent, { detail: { item, note } }));
}
const changed = (detail = '') => window.dispatchEvent(new CustomEvent(outboxEvent, { detail }));
export function storageWarning() {
  changed('storage');
}

function positionOf(value: unknown): value is Position {
  const pos = value as Position | null;
  return !!pos && typeof pos.lastReadPosition === 'string' && Number.isFinite(pos.readingPercentage);
}

// The clock gets one synchronous chance to close a foreground interval and
// flush a debounced turn. Offline calls outside that boundary still fail.
let capturing = false;
export function captureInterruptedReading(finish: () => void) {
  capturing = true;
  try { finish(); } finally { capturing = false; }
}

export function readingOutbox(
  scope: () => string | undefined,
  send: Sender,
  receive?: (key: string, receipt: Partial<CloudBook> & { seq?: number }) => void,
) {
  const versions = new Map<string, ProgressReceipt>();
  const choices = new Map<string, Pending>();
  const undo = new Map<string, {
    item: Pending;
    cancel: () => void;
    commit: () => void;
    done: Promise<string>;
  }>();
  const requests = new Set<AbortController>();
  const moves = new Map<
    string,
    { current: Pending; next?: Pending; done: Promise<ProgressReceipt | undefined> }
  >();
  let reading:
    | {
        key: string;
        fileSha256?: string;
        title?: string;
        position: Position;
        beforeFirstPage?: ProgressReceipt;
        accepts?: (position: string) => boolean;
      }
    | undefined;
  let activeScope = scope();
  let epoch = connectionEpoch();
  let generation = 0;

  // Keep the original operation IDs for unacknowledged intervals. These
  // records live only in this page, across a network loss in the same login.
  const charging = new Map<string, Pending>();
  const interrupted = new Map<string, Pending>();
  let owner: string | undefined;
  let recoveryNotice: 'saved' | 'conflict' | 'failed' | 'changed' | undefined;
  function warnBeforeLeave(e: BeforeUnloadEvent) {
    e.preventDefault();
    e.returnValue = true;
  }
  function hold(item: Pending, replace = false) {
    if (!activeScope || (owner && owner !== activeScope)) return;
    owner = activeScope;
    const time = item.kind === 'reading-time';
    const id = time ? 'time:' + item.id : 'progress:' + item.key;
    if (replace || !interrupted.has(id)) interrupted.set(id, time ? item : {
      ...item,
      body: {
        baseProgressHlc: choices.has(item.key) ? undefined : versions.get(item.key)?.progressHlc,
        ...item.body,
      },
    });
    window.addEventListener('beforeunload', warnBeforeLeave);
  }
  function clearInterrupted() {
    owner = undefined;
    interrupted.clear();
    recoveryNotice = undefined;
    window.removeEventListener('beforeunload', warnBeforeLeave);
  }

  function reset(event?: Event) {
    if (event?.type === 'offline' || !cloudAvailable() || !navigator.onLine) {
      // All of these listeners target window. Their order differs between
      // browsers. Close the clock explicitly before losing the base revision.
      window.dispatchEvent(new Event(interruptReadingEvent));
      for (const item of charging.values()) hold(item);
      for (const move of moves.values()) hold(move.next ?? move.current);
      for (const item of choices.values()) hold(item);
    }
    charging.clear();
    generation++;
    activeScope = scope();
    epoch = connectionEpoch();
    const waiting = [...undo.values()];
    const hadRows = waiting.length || choices.size;
    undo.clear();
    choices.clear();
    moves.clear();
    versions.clear();
    reading = undefined;
    for (const controller of requests) controller.abort();
    requests.clear();
    for (const entry of waiting) entry.cancel();
    if (hadRows) changed();
  }
  if (typeof window !== 'undefined') {
    window.addEventListener('anx:cloud-paused', reset);
    window.addEventListener('offline', reset);
  }

  function current() {
    if (activeScope !== scope() || epoch !== connectionEpoch()) reset();
    return !!activeScope && cloudAvailable() && navigator.onLine;
  }
  function check(start: number) {
    if (!current() || start !== generation)
      throw new DOMException('云库连接已变化，请重新核对。', 'AbortError');
  }
  function pending() {
    if (!current()) return [];
    return [...choices.values(), ...Array.from(undo.values(), (v) => v.item)];
  }
  function discard(id: string) {
    const waiting = undo.get(id);
    if (!waiting || Date.now() >= waiting.item.notBefore!) return;
    undo.delete(id);
    waiting.cancel();
    changed();
  }

  function remember(key: string, receipt: ProgressReceipt) {
    if (!receipt.progressHlc || (versions.get(key)?.serverSeq ?? 0) > (receipt.serverSeq ?? 0)) return false;
    versions.set(key, receipt);
    return true;
  }
  function trackReading(key: string, initial: ProgressReceipt) {
    if (!current()) return () => {};
    const fileSha256 = initial.fileSha256 || undefined;
    // Do not let a PATCH or unresolved choice from a replaced original
    // absorb turns from the reader that has just opened its replacement.
    if (otherEdition(moves.get(key)?.current.body?.fileSha256, fileSha256)) moves.delete(key);
    if (otherEdition(choices.get(key)?.body?.fileSha256, fileSha256)) {
      choices.delete(key);
      changed();
    }
    const reader = { key, fileSha256, title: initial.title, position: initial };
    reading = reader;
    remember(key, initial);
    return () => {
      if (reading === reader) reading = undefined;
    };
  }
  function markPosition(
    key: string,
    position: Position,
    options?: { first?: boolean; accepts?: (remote: string) => boolean },
  ) {
    if (!current() || reading?.key !== key || !position.lastReadPosition ||
        otherEdition(reading.fileSha256, position.fileSha256)) return;
    if (options?.accepts) reading.accepts = options.accepts;
    if (options?.first && reading.position.lastReadPosition) return;
    reading.position = position;
    if (reading.beforeFirstPage) {
      const delayed = reading.beforeFirstPage;
      delete reading.beforeFirstPage;
      observeProgress(key, delayed);
    }
  }
  function offer(key: string, local: Position, remote: ProgressReceipt, body?: ReadingWrite['body']) {
    const previous = choices.get(key);
    if (previous?.conflict && (previous.conflict.serverSeq ?? 0) > (remote.serverSeq ?? 0)) return;
    const { lastReadPosition, readingPercentage } = local;
    if (lastReadPosition === remote.lastReadPosition) {
      if (choices.delete(key)) changed();
      return;
    }
    const { progressHlc, serverSeq } = remote;
    const fileSha256 = body?.fileSha256 || (reading?.key === key ? reading.fileSha256 : undefined);
    choices.set(key, {
      id: operationId(),
      kind: 'progress',
      key,
      created: Date.now(),
      body: { ...body, fileSha256, lastReadPosition, readingPercentage },
      interrupted: interrupted.has('progress:' + key) || (previous?.interrupted && previous.body === body),
      conflict: {
        title: remote.title ?? (reading?.key === key ? reading.title : previous?.conflict?.title),
        lastReadPosition: remote.lastReadPosition,
        readingPercentage: remote.readingPercentage,
        progressHlc,
        serverSeq,
      },
    });
    changed();
  }

  // SSE and book GETs share this gate. A GET can see this tab's PATCH before
  // its response arrives; it must not be offered as a move by another reader.
  function observeProgress(key: string, receipt: ProgressReceipt) {
    if (!current() || !receipt.progressHlc) return;
    const version = versions.get(key);
    const flight = moves.get(key);
    const active = reading?.key === key ? reading : undefined;
    if ((version?.serverSeq ?? 0) > (receipt.serverSeq ?? 0)) return;
    if (otherEdition(active?.fileSha256 ?? choices.get(key)?.body?.fileSha256 ??
        flight?.current.body?.fileSha256, receipt.fileSha256)) {
      // A metadata refresh is not a second device turning the same book.
      if (choices.delete(key)) changed();
      return;
    }
    if (
      receipt.progressHlc === version?.progressHlc ||
      !receipt.lastReadPosition ||
      !positionOf(receipt) ||
      (active?.accepts && !active.accepts(receipt.lastReadPosition)) ||
      flight?.current.body?.lastReadPosition === receipt.lastReadPosition
    ) {
      remember(key, receipt);
      return;
    }
    const choice = choices.get(key);
    if (!active) {
      // A newer SSE event can beat the last PATCH receipt while leaving
      // the reader. Preserve the final turn, but offer no unrelated books.
      const last = choice?.body ?? flight?.next?.body ?? flight?.current.body;
      remember(key, receipt);
      if (positionOf(last)) offer(key, last, receipt, last);
      return;
    }
    if (!active.position.lastReadPosition) {
      if ((active.beforeFirstPage?.serverSeq ?? 0) <= (receipt.serverSeq ?? 0))
        active.beforeFirstPage = receipt;
      return;
    }
    remember(key, receipt);
    // After reconnect, the newly opened reader shows the cloud position.
    // Preserve the unsent turn through further SSE updates until a real turn
    // or an explicit choice replaces it.
    const local = choice?.interrupted && positionOf(choice.body) ? choice.body : active.position;
    offer(key, local, receipt, choice?.body);
  }

  async function request(start: number, url: string, init: RequestInit, choice?: Pending) {
    check(start);
    const controller = new AbortController();
    requests.add(controller);
    const timer = window.setTimeout(() => controller.abort(), 15000);
    try {
      const result = await send(url, { ...init, signal: controller.signal });
      check(start);
      controller.signal.throwIfAborted();
      return result;
    } catch (error) {
      if (start === generation && current()) {
        const { status, code } = (error ?? {}) as { status?: number; code?: string };
        if (!status || status >= 500) reportConnectionLoss();
        else if (status === 409 && code === 'book_changed') {
          if (choice && choices.get(choice.key) === choice) choices.delete(choice.key);
          storageWarning();
        } else if (status === 409 && (code === 'note_changed' || url.includes('/notes/'))) changed('note-conflict');
      }
      throw error;
    } finally {
      clearTimeout(timer);
      requests.delete(controller);
    }
  }

  function progressReceipt(data: unknown): ProgressReceipt {
    if (!positionOf(data) || !(data as ProgressReceipt).progressHlc || (data as CloudBook).isDeleted)
      throw Error('云端未确认阅读位置。');
    return data as ProgressReceipt;
  }
  async function resolveProgress(item: Pending, choice: 'local' | 'cloud') {
    if (!current() || !item.conflict || choices.get(item.key) !== item) return;
    const start = generation;
    const url = '/api/books/' + encodeURIComponent(item.key);
    const local = choice === 'local';
    const result = await request(
      start,
      local ? url + '/progress' : url,
      local
        ? {
            method: 'PATCH',
            headers: { 'X-Anx-Operation': operationId(), 'X-Anx-Tab': readingTab },
            body: JSON.stringify({ ...item.body, resolveProgressHlc: item.conflict.progressHlc }),
            keepalive: true,
          }
        : { method: 'GET' },
      item,
    );
    check(start);
    const receipt = progressReceipt(result);
    if (choices.get(item.key) !== item) return;
    if (otherEdition(item.body?.fileSha256, receipt.fileSha256)) {
      choices.delete(item.key);
      storageWarning();
      throw Error('原件版本已变化，请重新打开本书。');
    }
    if (!remember(item.key, receipt)) return;
    receive?.(item.key, receipt);
    if (local && receipt.lastReadPosition !== item.body?.lastReadPosition) {
      offer(item.key, item.body as Position, receipt, item.body);
      throw new Error('云端位置又有变化，请重新选择。');
    }
    choices.delete(item.key);
    const { lastReadPosition, readingPercentage } = receipt;
    markPosition(item.key, { lastReadPosition, readingPercentage });
    changed();
    window.dispatchEvent(
      new CustomEvent(resolvedProgressEvent, {
        detail: { bookKey: item.key, lastReadPosition, readingPercentage },
      }),
    );
  }

  // Serialize only turns in the same book. Coalesce turns while a PATCH is
  // on the wire and advance the base only on its own confirmed response.
  async function move(item: Pending, start: number) {
    const { key, body } = item;
    if (!positionOf(body)) throw Error('阅读位置无效。');
    if (reading?.key === key && otherEdition(reading.fileSha256, body.fileSha256))
      throw new DOMException('原件版本已变化，请重新打开本书。', 'AbortError');
    markPosition(key, body);
    const choice = choices.get(key);
    if (choice?.conflict && !otherEdition(choice.body?.fileSha256, body.fileSha256)) {
      offer(key, body, choice.conflict, body);
      return;
    }
    const active = moves.get(key);
    if (active && !otherEdition(active.current.body?.fileSha256, body.fileSha256)) {
      active.next = item;
      return active.done;
    }
    const flight: { current: Pending; next?: Pending; done: Promise<ProgressReceipt | undefined> } = {
      current: item,
      done: Promise.resolve(undefined),
    };
    moves.set(key, flight);
    flight.done = (async () => {
      try {
        for (;;) {
          const sent = flight.current;
          const result = await request(start, '/api/books/' + encodeURIComponent(key) + '/progress', {
            method: 'PATCH',
            headers: { 'X-Anx-Operation': sent.id, 'X-Anx-Tab': readingTab },
            body: JSON.stringify({ baseProgressHlc: versions.get(key)?.progressHlc, ...sent.body }),
            keepalive: true,
          });
          check(start);
          if (moves.get(key) !== flight) return;
          const receipt = progressReceipt(result);
          if (otherEdition(sent.body?.fileSha256, receipt.fileSha256))
            throw Error('原件版本已变化，请重新打开本书。');
          if (!remember(key, receipt)) return;
          receive?.(key, receipt);
          if (receipt.lastReadPosition !== sent.body?.lastReadPosition) {
            const latest = flight.next?.body ?? sent.body;
            offer(key, reading?.key === key ? reading.position : (latest as Position), receipt, latest);
            return;
          }
          if (choices.has(key)) return;
          if (!flight.next) return receipt;
          flight.current = flight.next;
          flight.next = undefined;
        }
      } finally {
        if (moves.get(key) === flight) moves.delete(key);
      }
    })();
    return flight.done;
  }

  function reversibleChange(item: Pending, start: number, onNote?: (note: CloudNote) => void) {
    if (Array.from(undo.values()).some((entry) => entry.item.key === item.key))
      throw Error('这条想法仍可撤销，请先完成或撤销上次修改。');
    check(start);
    item.notBefore = Date.now() + 10000;
    let commit!: () => void, cancel!: () => void;
    const ready = new Promise<void>((resolve, reject) => {
      let waiting = true;
      commit = () => {
        if (!waiting) return;
        waiting = false;
        clearTimeout(timer);
        // Keep the preview in place until the receipt updates the cache.
        item.notBefore = Date.now();
        changed();
        resolve();
      };
      cancel = () => {
        clearTimeout(timer);
        reject(Error('已取消'));
      };
      const timer = window.setTimeout(commit, 10000);
    });
    const done = ready.then(() => {
      check(start);
      return writeNote(item, start, onNote);
    }).finally(() => {
      if (undo.delete(item.id)) changed();
    });
    undo.set(item.id, { item, cancel, commit, done });
    changed();
    return done;
  }

  // An invitation must use the same messages the reader sees. Commit only
  // changes at this passage, including any already waiting for their receipt.
  async function flushThoughts(bookKey: string, cfi: string) {
    for (;;) {
      const changes = [...undo.values()].filter(({ item }) =>
        item.original?.bookKey === bookKey && item.original.cfi === cfi);
      if (!changes.length) return;
      for (const change of changes) change.commit();
      await Promise.all(changes.map(change => change.done));
    }
  }

  async function sendTime(item: Pending, start: number) {
    charging.set(item.id, item);
    try {
      const receipt = await request(start, '/api/books/' + encodeURIComponent(item.key) + '/reading-time', {
        method: 'POST',
        headers: { 'X-Anx-Operation': item.id, 'X-Anx-Tab': readingTab },
        body: JSON.stringify(item.body),
        keepalive: true,
      }) as { totalReadingSeconds: number; seq: number; ok: boolean };
      check(start);
      if (!receipt?.ok || !Number.isSafeInteger(receipt.totalReadingSeconds) || !Number.isFinite(receipt.seq))
        throw Error('云端未确认阅读时长。');
      receive?.(item.key, { totalReadingSeconds: receipt.totalReadingSeconds, seq: receipt.seq });
      return item.id;
    } finally {
      if (start === generation) charging.delete(item.id);
    }
  }

  // Called after /me and the new web-state snapshot, before showing the
  // reader. An online event alone cannot establish identity or freshness.
  async function recover(onPosition?: (item: Pending) => void) {
    if (!interrupted.size || !current()) return;
    if (activeScope !== owner) {
      clearInterrupted();
      recoveryNotice = 'changed';
      return;
    }
    const start = generation;
    const books = new Map<string, ProgressReceipt>();
    let failed = false;
    for (const [id, item] of interrupted) {
      const { key, body } = item;
      try {
        let book = books.get(key);
        if (!book) {
          const data = await request(start, '/api/books/' + encodeURIComponent(key), { method: 'GET', cache: 'no-store' });
          check(start);
          book = progressReceipt(data);
          if ((data as CloudBook).bookKey !== key) throw Error('书籍已变化');
          books.set(key, book);
        }
        if ((book.fileSha256 || '') !== (body?.fileSha256 || '')) throw Error('原件已变化');
        if (item.kind === 'reading-time') {
          await sendTime(item, start);
        } else if (positionOf(body)) {
          remember(key, book);
          if (body.lastReadPosition === book.lastReadPosition &&
              (body.readingPercentage === book.readingPercentage || item.body?.baseProgressHlc !== book.progressHlc)) {
            onPosition?.(item);
          } else if (item.body?.baseProgressHlc !== book.progressHlc) {
            // A concurrent move or a choice that was already open before
            // disconnect is still a choice, even after reloading the book.
            offer(key, body, book, body);
          } else if (await move(item, start)) {
            onPosition?.(item);
          }
        }
        check(start);
      } catch {
        // If the connection dropped again, keep this and all later records.
        check(start);
        failed = true;
      }
      interrupted.delete(id);
    }
    clearInterrupted();
    recoveryNotice = failed ? 'failed' : choices.size ? 'conflict' : 'saved';
  }

  async function saveWithId(write: ReadingWrite, onNote?: (note: CloudNote) => void) {
    const item: Pending = { ...write, id: operationId(), created: Date.now() };
    if (item.kind === 'reading-time') {
      item.body = { ...item.body, idempotencyKey: 'web-time-' + item.id };
      if (capturing) {
        hold(item);
        return item.id;
      }
    }
    if (!current()) throw Error('无法连接云库，未提交修改。');
    const start = generation;
    if (item.kind === 'reading-time') return sendTime(item, start);
    if (item.kind === 'progress') {
      await move(item, start);
      return item.id;
    }
    if (item.kind === 'notes' && item.body?.type === 'thought') {
      item.body = { ...item.body, clientThoughtId: operationId() };
    }
    if (item.original?.isThought && (item.kind === 'delete' ||
        (item.kind === 'edit' && item.body?.readerNote != null))) {
      return reversibleChange(item, start, onNote);
    }
    return writeNote(item, start, onNote);
  }
  async function writeNote(item: Pending, start: number, onNote?: (note: CloudNote) => void) {
    if (item.kind === 'progress' || item.kind === 'reading-time') throw Error('无效的笔记操作。');
    const key = encodeURIComponent(item.key);
    const routes = {
      opened: ['POST', '/api/books/' + key + '/opened'],
      notes: ['POST', '/api/books/' + key + '/notes'],
      edit: ['PUT', '/api/notes/' + key],
      delete: ['DELETE', '/api/notes/' + key],
      'remove-mark': ['POST', '/api/notes/' + key + '/remove-mark'],
    };
    const [method, url] = routes[item.kind];
    const headers = new Headers({ 'X-Anx-Operation': item.id });
    const visit = item.kind === 'opened';
    if (visit) headers.set('X-Anx-Tab', readingTab);
    if (item.base != null) headers.set('X-Anx-Base-Seq', String(item.base));
    const result = await request(start, url, {
      method,
      headers,
      body: JSON.stringify(item.body),
      keepalive: visit,
    });
    check(start);
    if (item.kind === 'opened') {
      const receipt = result as { lastReadAtIso?: string };
      if (!Number.isFinite(Date.parse(receipt?.lastReadAtIso ?? ''))) throw Error('云端未确认最近阅读时间。');
      receive?.(item.key, { lastReadAtIso: receipt.lastReadAtIso });
    } else {
      const note = result as CloudNote & { ok?: boolean; seq?: number; preserved?: CloudNote };
      const removing = item.kind === 'delete' || item.kind === 'remove-mark';
      if (
        !note?.noteKey ||
        (removing
          ? !note.ok || note.noteKey !== item.key || !Number.isFinite(note.seq)
          : !Number.isFinite(note.serverSeq) ||
            note.isDeleted ||
            (item.kind === 'edit' ? note.noteKey !== item.key : note.bookKey !== item.key)) ||
        (item.body?.type === 'thought' && note.thoughtId !== item.body.clientThoughtId)
      )
        throw Error('云端未确认笔记。');
      if (item.kind === 'remove-mark' && item.original?.readerNote?.trim()) {
        const kept = note.preserved;
        if (
          !kept?.isThought ||
          kept.noteKey === item.key ||
          !kept.noteKey ||
          kept.isDeleted ||
          kept.bookKey !== item.original.bookKey ||
          kept.cfi !== item.original.cfi ||
          kept.readerNote !== item.original.readerNote ||
          !Number.isFinite(kept.serverSeq)
        )
          throw Error('未能确认手记已保留，请核对云端笔记。');
      }
      notifyNoteReceipt(item, note);
      onNote?.(note);
      changed(item.kind);
    }
    return item.id;
  }
  async function save(write: ReadingWrite) {
    await saveWithId(write);
  }
  async function updateProgress(key: string, body: Record<string, unknown>) {
    if (capturing) {
      hold({ kind: 'progress', key, body, id: operationId(), created: Date.now() }, true);
      return false;
    }
    if (!current()) throw Error('无法连接云库，未提交阅读进度。');
    const start = generation;
    const result = await move({ kind: 'progress', key, body, id: operationId(), created: Date.now() }, start);
    check(start);
    return result?.lastReadPosition === body.lastReadPosition && versions.get(key) === result;
  }

  return {
    connected: current,
    flushThoughts,
    recover,
    clearInterrupted,
    hasInterrupted: () => interrupted.size > 0,
    consumeRecoveryNotice() {
      const message = recoveryNotice;
      recoveryNotice = undefined;
      return message;
    },
    async settle() {
      const first = generation;
      const limit = Date.now() + 26000;
      do {
        // A successful undo or its expiry can start another HTTP request
        // in a microtask. Let that continuation run before checking again.
        await new Promise(resolve => window.setTimeout(resolve, 16));
        if (!current() || first !== generation || choices.size || interrupted.size) return false;
        if (!moves.size && !requests.size && !undo.size) return true;
      } while (Date.now() < limit);
      return false;
    },
    save,
    saveWithId,
    updateProgress,
    pending,
    discard,
    resolveProgress,
    observeProgress,
    trackReading,
    markPosition,
  };
}
