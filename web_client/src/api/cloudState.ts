import { cloudAvailable, connectionEpoch, reportConnectionLoss } from './cloudConnection';

// The server owns this data. A mounted page has one synchronous view so that
// actions (including tool permission checks) never need browser storage.
export type WebIdentity = { libraryId: string; generation: string; deviceId: string };
export type StateEdit = { key: string; previous: string | null; value: string | null; strict?: true };
type Receipt = Record<string, string | null>;
type Save = (updates: StateEdit[]) => Promise<Receipt>;
type PendingEdit = StateEdit & { submitted?: string | null };
export type SaveIssue = PendingEdit & {
  reason: 'conflict' | 'rejected' | 'unconfirmed';
  attached: boolean;
  cloud?: string | null;
};
type Visit = {
  identity: WebIdentity;
  epoch: number;
  save: Save;
  edits: Map<string, StateEdit>;
  sending: Map<string, StateEdit>;
  issues: Set<SaveIssue>;
  writing?: Promise<void>;
};
export const stateChange = 'anx:cloud-state';
export const discardDraft = 'anx:discard-unsaved-draft';
const values = new Map<string, string>();
let visit: Visit | undefined;
const suffix = /:\d+-\d+-\d+-\d+$/;

// Wire keys contain no browser, device or database incarnation identifiers.
// A restored library gets a new generation without losing its preferences.
function scopedKey(name: string, id: WebIdentity) {
  const part = name.startsWith('draft.') ? name.match(suffix)?.[0] ?? '' : '';
  return JSON.stringify([part ? name.slice(0, -part.length) : name, id.libraryId, id.generation]) + part;
}

function wireKey(key: string, id: WebIdentity): string | null {
  const part = key.match(suffix)?.[0] ?? '';
  try {
    const [name, library, generation] = JSON.parse(part ? key.slice(0, -part.length) : key);
    if (typeof name !== 'string' || library !== id.libraryId || generation !== id.generation ||
        (part && !name.startsWith('draft.'))) return null;
    return name + part;
  } catch {
    return null;
  }
}

function live(v: Visit) {
  return v === visit && v.epoch === connectionEpoch() && cloudAvailable();
}

export const isCloudBound = () => !!visit && live(visit);

const listeners = new Set<() => void>();
let issues: SaveIssue[] = [];
export const saveIssues = () => issues;
export function observeSaves(listener: () => void) {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}

// Never write a recovery copy to browser storage. During an outage a copy is
// kept only in this page, invisible until the same authenticated visit returns.
let interrupted: { identity: WebIdentity; items: (PendingEdit | SaveIssue)[] } | undefined;
export const hasPendingSaves = () =>
  !!(visit?.edits.size || visit?.sending.size || visit?.issues.size || interrupted?.items.length);

function warnBeforeLeave(event: BeforeUnloadEvent) {
  if (!hasPendingSaves()) return;
  event.preventDefault();
  event.returnValue = true;
}

function protectEdits() {
  if (hasPendingSaves()) window.addEventListener('beforeunload', warnBeforeLeave);
  else window.removeEventListener('beforeunload', warnBeforeLeave);
}

function showIssues() {
  issues = visit ? [...visit.issues] : [];
  protectEdits();
  listeners.forEach((notify) => notify());
}

// A keystroke or deletion while a PATCH was in progress must survive with
// both possible bases (the old value and the value awaiting confirmation).
function latest(v: Visit, edit: StateEdit): PendingEdit {
  const next = v.edits.get(edit.key);
  return next ? { ...edit, submitted: edit.value, value: next.value } : edit;
}

export function resetCloudState(preserveInterrupted = false) {
  if (!preserveInterrupted) interrupted = undefined;
  else if (visit && !cloudAvailable()) {
    const v = visit;
    interrupted = {
      identity: v.identity,
      items: [
        ...v.issues,
        ...Array.from(v.sending.values(), (edit) => latest(v, edit)),
        ...Array.from(v.edits.values()).filter((e) => !v.sending.has(e.key)),
      ],
    };
  }
  visit = undefined;
  values.clear();
  showIssues();
}

function setValue(key: string, value: string | null) {
  if (value === null) values.delete(key);
  else values.set(key, value);
}

function sameBase(edit: PendingEdit, cloud: string | null) {
  return cloud === edit.previous || cloud === edit.submitted;
}

export function bindCloudState(identity: WebIdentity, entries: Record<string, string> = {}, save?: Save) {
  const previous = interrupted?.identity;
  const recovery = previous && previous.libraryId === identity.libraryId &&
    previous.generation === identity.generation && previous.deviceId === identity.deviceId
    ? interrupted!.items : [];
  resetCloudState();
  for (const [name, value] of Object.entries(entries)) {
    if (typeof value !== 'string') throw new Error('云端设置格式异常');
    values.set(scopedKey(name, identity), value);
  }
  const v: Visit = {
    identity, epoch: connectionEpoch(), edits: new Map(), sending: new Map(), issues: new Set(),
    save: save ?? (async (updates) => Object.fromEntries(updates.map(({ key, value }) => [key, value]))),
  };
  visit = v;
  for (const item of recovery) {
    const { key, value } = item;
    const scoped = scopedKey(key, identity);
    const cloud = values.get(scoped) ?? null;
    if (cloud === value) continue;
    // Never replay a rejected edit or keep repeating a failed recovery.
    // Reconcile first, then compare again in the server write transaction.
    if (!('reason' in item) && !item.strict && sameBase(item, cloud)) {
      v.edits.set(key, { key, previous: cloud, value, strict: true });
      setValue(scoped, value);
    } else {
      const reason = !sameBase(item, cloud) ? 'conflict' : 'reason' in item ? item.reason : 'unconfirmed';
      v.issues.add({ ...item, reason, cloud, attached: false });
    }
  }
  if (recovery.length) showIssues();
  if (v.edits.size) void commit(v).catch(() => {});
}

function updateSnapshot(v: Visit, entries: Receipt, confirmed = true) {
  if (!live(v)) return;
  const changed: string[] = [];
  let resolved = false;
  for (const [name, value] of Object.entries(entries)) {
    if (v.edits.has(name) || v.sending.has(name)) continue;
    let keepLocal = false;
    for (const issue of v.issues) {
      if (issue.key !== name) continue;
      if (confirmed && value === issue.value) {
        v.issues.delete(issue);
        resolved = true;
      } else if (issue.attached) keepLocal = true;
    }
    const key = scopedKey(name, v.identity);
    if (keepLocal || (values.get(key) ?? null) === value) continue;
    setValue(key, value);
    changed.push(key);
  }
  if (resolved) showIssues();
  if (changed.length) window.dispatchEvent(new CustomEvent(stateChange, { detail: changed }));
}

// A read begun before this page changed its settings must not roll them back.
let changeNumber = 0;
export function snapshotReceiver() {
  const v = visit;
  const start = changeNumber;
  return (entries: Receipt, full = false) => {
    if (!v || !live(v) || changeNumber !== start || v.writing || v.edits.size) return false;
    const result = { ...entries };
    if (full) {
      for (const key of values.keys()) {
        const name = wireKey(key, v.identity);
        if (name && !Object.hasOwn(result, name)) result[name] = null;
      }
      for (const { key } of v.issues) if (!Object.hasOwn(result, key)) result[key] = null;
    }
    updateSnapshot(v, result);
    return true;
  };
}

// These are transport targets, not a limit on the number or size of edits.
// Include JSON escaping, UTF-8, separators and the original value. A single
// larger edit must travel intact for the server's atomic comparison.
function nextBatch(v: Visit) {
  const batch: StateEdit[] = [];
  let bytes = '{"updates":[]}'.length;
  const encoder = new TextEncoder();
  for (const edit of v.edits.values()) {
    const size = encoder.encode(JSON.stringify(edit)).byteLength + (batch.length ? 1 : 0);
    if (batch.length && bytes + size > 8 * 1024 ** 2) break;
    bytes += size;
    batch.push(edit);
    if (batch.length === 64) break;
  }
  for (const edit of batch) {
    v.edits.delete(edit.key);
    v.sending.set(edit.key, edit);
  }
  return batch;
}

export class UnconfirmedSave extends Error {
  constructor() { super('云端未确认保存，请核对未保存的修改。'); }
}

export function checkReceipt(batch: StateEdit[], receipt: Receipt) {
  if (!receipt || typeof receipt !== 'object' || Array.isArray(receipt) ||
      Object.keys(receipt).length !== batch.length ||
      batch.some(({ key, value }) => !Object.hasOwn(receipt, key) ||
        (receipt[key] !== null && typeof receipt[key] !== 'string') ||
        (key.startsWith('draft.') && receipt[key] !== value))) throw new UnconfirmedSave();
}

async function submit(v: Visit, batch: StateEdit[]): Promise<void> {
  if (!live(v)) return;
  let receipt: Receipt;
  try {
    receipt = await v.save(batch);
    if (!live(v)) return;
    checkReceipt(batch, receipt);
  } catch (error) {
    if (!live(v)) return;
    const { status, code, name } = (error ?? {}) as { status?: number; code?: string; name?: string };
    const conflict = code === 'web_state_changed';
    const refused = conflict || code === 'invalid_web_state' || status === 400 || status === 413 || status === 422;
    // Only a definitive, atomic rejection allows safe subdivision. A missing
    // response must never turn one PATCH into a series of speculative writes.
    if (refused && batch.length > 1) {
      const mid = Math.floor(batch.length / 2);
      await submit(v, batch.slice(0, mid));
      await submit(v, batch.slice(mid));
      return;
    }
    if (!refused && !status && !(error instanceof UnconfirmedSave) &&
        name !== 'TimeoutError' && name !== 'SyntaxError') {
      reportConnectionLoss('云端没有确认保存，请重新连接后核对');
      throw error;
    }
    for (const edit of batch) {
      const item = latest(v, edit);
      v.sending.delete(edit.key);
      v.edits.delete(edit.key);
      if (refused && !conflict && item.value === edit.previous) continue;
      const attached = edit.key.startsWith('draft.');
      v.issues.add({ ...item, attached, reason: conflict ? 'conflict' : refused ? 'rejected' : 'unconfirmed' });
      // Rejected permissions must never be treated as an effective grant.
      if (!attached) updateSnapshot(v, { [edit.key]: edit.previous }, false);
    }
    changeNumber++;
    showIssues();
    return;
  }
  for (const edit of batch) v.sending.delete(edit.key);
  changeNumber++;
  updateSnapshot(v, receipt);
}

function commit(v: Visit) {
  if (v.writing) return v.writing;
  protectEdits();
  v.writing = Promise.resolve().then(async () => {
    while (live(v) && v.edits.size) await submit(v, nextBatch(v));
  }).finally(() => {
    v.writing = undefined;
    if (live(v) && v.edits.size) void commit(v).catch(() => {});
    protectEdits();
  });
  return v.writing;
}

function write(key: string, value: string | null) {
  const current = values.get(key) ?? null;
  if (value === current || !cloudAvailable()) return;
  const v = visit;
  const name = v && wireKey(key, v.identity);
  if (v && (!name || !live(v))) return;
  setValue(key, value);
  changeNumber++;
  if (!v || !name) return;
  const held = [...v.issues].find((item) => item.key === name && item.attached);
  const pending = v.edits.get(name) ?? held;
  const previous = pending ? pending.previous : current;
  if (held) v.issues.delete(held);
  if (previous === value && !held) v.edits.delete(name);
  else v.edits.set(name, { key: name, previous, value, ...(pending?.strict || held ? { strict: true } : {}) });
  if (held) showIssues();
  void commit(v).catch(() => {});
}

// The user may retry only after a fresh server read. Ignore decisions from
// another visit, a superseded editor or an older copy of this dialog.
export function saveReviewReceiver(issue: SaveIssue) {
  const v = visit;
  if (!v || !live(v) || !v.issues.has(issue)) return;
  const { key, value } = issue;
  const scoped = scopedKey(key, v.identity);
  const viewed = values.get(scoped) ?? null;
  return (cloud: string | null, retry: boolean) => {
    if (!live(v) || !v.issues.has(issue)) return;
    if (v.edits.has(key) || v.sending.has(key) || (values.get(scoped) ?? null) !== viewed) {
      throw new UnconfirmedSave();
    }
    v.issues.delete(issue);
    changeNumber++;
    if (retry && cloud !== value && !sameBase(issue, cloud)) {
      v.issues.add({ ...issue, reason: 'conflict', cloud });
    } else {
      const next = retry ? value : cloud;
      if (retry && cloud !== value) {
        v.edits.set(key, { key, value, previous: cloud, strict: true });
        void commit(v).catch(() => {});
      }
      if (viewed !== next) {
        setValue(scoped, next);
        if (!retry && issue.attached)
          window.dispatchEvent(new CustomEvent(discardDraft, { detail: scoped }));
        window.dispatchEvent(new CustomEvent(stateChange, { detail: [scoped] }));
      }
    }
    showIssues();
  };
}

export const cloudState = {
  getItem(key: string) { return values.get(key) ?? null; },
  keys() { return [...values.keys()]; },
  setItem: (key: string, value: string) => write(key, value),
  removeItem: (key: string) => write(key, null),
  // An accepted question consumed its own cloud draft atomically. Do not
  // issue a second delete that could race another editor's next message.
  acceptRemoval(key: string, previous: string) {
    if ((visit && !live(visit)) || values.get(key) !== previous) return;
    values.delete(key);
    changeNumber++;
  },
  async flush(allowUnconfirmed = false) {
    const v = visit;
    if (!v) return;
    while (live(v) && (v.writing || v.edits.size)) await commit(v);
    if (!live(v)) throw Error('云库连接已变更');
    if (!allowUnconfirmed && v.issues.size) throw new UnconfirmedSave();
  },
};
