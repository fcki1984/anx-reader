import { cloudAvailable, connectionEpoch, reportConnectionLoss } from './cloudConnection';

// The server owns this data. A mounted page has one synchronous view so that
// actions (including tool permission checks) never need browser storage.
export type WebIdentity = { libraryId: string; generation: string; deviceId: string };
export type StateEdit = { key: string; previous: string | null; value: string | null };
type Receipt = Record<string, string | null>;
type Save = (updates: StateEdit[]) => Promise<Receipt>;
type Visit = {
  identity: WebIdentity;
  epoch: number;
  save: Save;
  edits: Map<string, StateEdit>;
  writing?: Promise<void>;
};
export const stateChange = 'anx:cloud-state';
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

export function resetCloudState() {
  visit = undefined;
  values.clear();
}

export function bindCloudState(identity: WebIdentity, entries: Record<string, string> = {}, save?: Save) {
  resetCloudState();
  for (const [name, value] of Object.entries(entries)) {
    if (typeof value !== 'string') throw new Error('云端设置格式异常');
    values.set(scopedKey(name, identity), value);
  }
  visit = {
    identity, epoch: connectionEpoch(), edits: new Map(),
    save: save ?? (async (updates) => Object.fromEntries(updates.map(({ key, value }) => [key, value]))),
  };
}

function updateSnapshot(v: Visit, entries: Receipt) {
  if (!live(v)) return;
  const changed: string[] = [];
  for (const [name, value] of Object.entries(entries)) {
    if (v.edits.has(name)) continue;
    const key = scopedKey(name, v.identity);
    if ((values.get(key) ?? null) === value) continue;
    if (value === null) values.delete(key);
    else values.set(key, value);
    changed.push(key);
  }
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
    }
    updateSnapshot(v, result);
    return true;
  };
}

function commit(v: Visit) {
  if (v.writing) return v.writing;
  // Coalesce changes made in one interaction. Only the current live visit
  // may send them. A lost response is never permission to repeat a PATCH.
  v.writing = Promise.resolve().then(async () => {
    while (live(v) && v.edits.size) {
      const batch = [...v.edits.values()].slice(0, 64);
      for (const edit of batch) v.edits.delete(edit.key);
      const receipt = await v.save(batch);
      if (!live(v)) return;
      if (!receipt || batch.some(({key}) => !Object.hasOwn(receipt, key) ||
          (receipt[key] !== null && typeof receipt[key] !== 'string'))) throw Error('未收到保存结果');
      changeNumber++;
      updateSnapshot(v, receipt);
    }
  }).catch((error) => {
    if (live(v)) {
      v.edits.clear();
      reportConnectionLoss(error?.code === 'web_state_changed'
        ? '其他页面更新了设置，请重新读取云书库'
        : '云端没有确认保存，请重新连接后核对');
    }
    throw error;
  }).finally(() => {
    v.writing = undefined;
    if (live(v) && v.edits.size) void commit(v).catch(() => {});
  });
  return v.writing;
}

function write(key: string, value: string | null) {
  const current = values.get(key) ?? null;
  if (value === current || !cloudAvailable()) return;
  const v = visit;
  const name = v && wireKey(key, v.identity);
  if (v && (!name || !live(v))) return;
  if (value === null) values.delete(key);
  else values.set(key, value);
  changeNumber++;
  if (!v || !name) return;
  const previous = v.edits.get(name)?.previous;
  if (previous === value) v.edits.delete(name);
  else v.edits.set(name, { key: name, previous: previous === undefined ? current : previous, value });
  void commit(v).catch(() => {}); // The shared connection screen reports errors.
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
  async flush() {
    const v = visit;
    if (!v) return;
    while (live(v) && (v.writing || v.edits.size)) await commit(v);
    if (!live(v)) throw Error('云库连接已变更');
  },
};
