import { cloudState } from './cloudState';
import { ApiError, libraryStorageKey, requestJson } from './client';
import type { ReadingDataItem } from './types';
export { modelTargets as memoryModels } from './optionalModels';

export type MemorySource = { sessionId: string; messageId: string };
export type MemoryData = { text: string; tags: string[]; sources?: MemorySource[] };
export type MemoryItem = ReadingDataItem<MemoryData>;
export type LocalMemory = {
  source?: string;
  session?: string;
  paused?: boolean;
  automatic?: boolean;
  originals?: { id: string; data: MemoryData; local: LocalMemory; revision?: string }[];
};
export const memoryDefaults = { enabled: false, attachAll: false, route: '', rules: '', effort: 'auto' };
export const memoryEvent = 'anx:personal-memory';
export const settingsKey = () => libraryStorageKey('auto-memory-v1');

function normalizedMemory(text: string) {
  return text.toLocaleLowerCase().normalize('NFKC').replace(/[\p{P}\p{S}\s]+/gu, '');
}

function memoryFeatures(text: string) {
  const compact = normalizedMemory(text);
  const chars = Array.from(compact);
  const features = new Set<string>();
  for (let i = 0; i + 1 < chars.length; i++) features.add(chars[i] + chars[i + 1]);
  const words = text.toLocaleLowerCase().normalize('NFKC').match(/[\p{L}\p{N}]+/gu) ?? [];
  for (const word of words) if (word.length > 1) features.add('w:' + word);
  return { compact, features };
}

// Suggestions are read-only and use simple overlapping text features. They
// never change either record; the user still reviews and invokes the normal
// version-checked merge and undo flow.
export function similarMemoryPairs(items: MemoryItem[]) {
  const candidates = items.slice(0, 500).filter((item) =>
    !!item.revision && !item.hasConflict && (item.data.sources?.length ?? 0) > 0,
  );
  const all = items.slice(0, 500).filter((item) => !!item.revision && !item.hasConflict);
  const result: Array<{ automatic: MemoryItem; existing: MemoryItem; score: number }> = [];
  const seenPairs = new Set<string>();
  const featureCache = new Map<string, ReturnType<typeof memoryFeatures>>();
  const features = (item: MemoryItem) => {
    let value = featureCache.get(item.id);
    if (!value) {
      value = memoryFeatures(item.data.text);
      featureCache.set(item.id, value);
    }
    return value;
  };
  for (const automatic of candidates) {
    for (const existing of all) {
      if (automatic.id === existing.id) continue;
      const pairKey = [automatic.id, existing.id].sort().join('\u0000');
      if (seenPairs.has(pairKey)) continue;
      const a = features(automatic);
      const b = features(existing);
      if (Math.min(a.compact.length, b.compact.length) < 8) continue;
      const smaller = a.compact.length <= b.compact.length ? a.compact : b.compact;
      const contained = smaller.length >= 12 && (a.compact.includes(b.compact) || b.compact.includes(a.compact));
      const sharedPhrase = Array.from(
        { length: Math.max(0, Math.min(16, smaller.length) - 6) },
        (_, index) => Math.min(16, smaller.length) - index,
      ).some((length) => {
        if (length / smaller.length < 0.65) return false;
        for (let start = 0; start + length <= smaller.length; start++) {
          if (a.compact.includes(smaller.slice(start, start + length)) &&
              b.compact.includes(smaller.slice(start, start + length))) return true;
        }
        return false;
      });
      let common = 0;
      for (const feature of a.features) if (b.features.has(feature)) common++;
      const score = contained || sharedPhrase ? 1 : (2 * common) / (a.features.size + b.features.size || 1);
      if (score >= 0.62) {
        seenPairs.add(pairKey);
        result.push({ automatic, existing, score });
      }
    }
  }
  return result.sort((a, b) => b.score - a.score).slice(0, 10);
}
const infoKey = (id: string) => libraryStorageKey('personal-memory-v1.' + id);
const reportKey = () => libraryStorageKey('personal-memory-report-v1');
function stored<T>(key: string, initial: T): T {
  try {
    const value = JSON.parse(cloudState.getItem(key) ?? 'null');
    return value && typeof value === 'object' && !Array.isArray(value) ? value : initial;
  } catch {
    return initial;
  }
}
function write(key: string, value: unknown) {
  if (value) cloudState.setItem(key, JSON.stringify(value));
  else cloudState.removeItem(key);
  window.dispatchEvent(new Event(memoryEvent));
}
export function localMemory(id: string) {
  return stored<LocalMemory>(infoKey(id), {});
}
const lastKey = (session: string) => libraryStorageKey('personal-memory-last.' + session);
const materialsKey = (session: string, message: string) =>
  libraryStorageKey('chat-materials-v1.' + JSON.stringify([session, message]));
type Receipt = { ids?: string[]; messageId?: string; revision?: number };
type Materials = {
  ids?: string[];
  otherBooks?: { bookKey: string; fileSha256: string }[];
};
function inLibrary(key: string, prefix: string) {
  try {
    const name = JSON.parse(key)[0];
    return typeof name === 'string' && name.startsWith(prefix) && libraryStorageKey(name) === key;
  } catch {
    return false;
  }
}
export function saveLocalMemory(id: string, value?: LocalMemory) {
  if (value) write(infoKey(id), value);
  else forgetMemories([id]);
}

// Erase the source and undo data as well as references to a forgotten
// memory. A receipt can contain other, still valid materials for that turn.
export function forgetMemories(ids: string[]) {
  const remove = new Set(ids);
  if (!remove.size) return;
  for (const id of remove) cloudState.removeItem(infoKey(id));
  for (const key of cloudState.keys()) {
    if (inLibrary(key, pendingPrefix)) {
      const pending = stored<LocalMemory>(key, {});
      if (!pending.originals?.some((item) => remove.has(item.id))) continue;
      const originals = pending.originals.filter((item) => !remove.has(item.id));
      write(key, originals.length ? { ...pending, originals } : undefined);
      continue;
    }
    if (!inLibrary(key, 'personal-memory-last.') && !inLibrary(key, 'chat-materials-v1.')) continue;
    const receipt = stored<Materials & Receipt>(key, {});
    if (!receipt.ids?.some((id) => remove.has(id))) continue;
    const remaining = receipt.ids.filter((id) => !remove.has(id));
    if (remaining.length) receipt.ids = remaining;
    else {
      delete receipt.ids;
      delete receipt.messageId;
    }
    write(key, Object.keys(receipt).length ? receipt : undefined);
  }
  window.dispatchEvent(new Event(memoryEvent));
}
// Receipts are for reviewing a saved answer. They never enter a new request.
export function usedEdition(session: string, messageId: string, bookKey: string) {
  const receipt = stored<Materials>(materialsKey(session, messageId), {});
  return receipt.otherBooks?.find((item) => item.bookKey === bookKey)?.fileSha256;
}
export function lastUsed(session: string, messageId?: string) {
  if (!session || messageId === '') return [];
  const receipt = stored<Receipt>(messageId ? materialsKey(session, messageId) : lastKey(session), {});
  return Array.isArray(receipt.ids)
    ? [...new Set(receipt.ids.filter((id) => typeof id === 'string' && id.length > 0))].slice(0, 10)
    : [];
}
export function recordLastUse(
  session: string,
  ids: string[],
  messageId?: string,
  revision?: number,
  turn: Materials = {},
) {
  try {
    if (!session) return;
    if (messageId && (ids.length || turn.otherBooks?.length)) {
      const receipt: Materials = {
        ...(ids.length && { ids }),
        otherBooks: turn.otherBooks?.map(({ bookKey, fileSha256 }) => ({
          bookKey,
          fileSha256,
        })),
      };
      write(materialsKey(session, messageId), receipt);
    }
    const key = lastKey(session);
    const previous = stored<Receipt>(key, {});
    if (revision && previous.revision && revision < previous.revision) return;
    if (ids.length) write(key, { ids, messageId, revision });
    else if (previous.ids?.length || previous.revision) {
      // A late stream must not restore a badge on a newer answer.
      write(key, revision ? { revision } : undefined);
    }
  } catch {
    // The conversation has already been saved. A failed receipt must not replay it.
  }
}
export function memorySettings() {
  return { ...memoryDefaults, ...stored(settingsKey(), memoryDefaults) };
}
export function memoryEnabled(override?: string) {
  const local = memorySettings();
  return override === 'all' || (override !== 'off' && local.enabled === true && local.attachAll === true);
}

export function previewMemories(sessionId: string, tip?: number, retryMessageId?: string) {
  const params = new URLSearchParams();
  if (sessionId) params.set('sessionId', sessionId);
  if (sessionId && retryMessageId) params.set('retryMessageId', retryMessageId);
  else if (sessionId && tip !== undefined) params.set('tip', String(tip));
  return requestJson<{ items: { id: string; text: string }[] }>(
    '/api/ai/memory/preview' + (params.size ? '?' + params : ''),
  );
}

export function saveMemorySettings(values: Omit<typeof memoryDefaults, 'attachAll'> & { attachAll?: boolean }) {
  write(settingsKey(), values);
}

export function stopPendingMemory() {
  return requestJson<{ ok: boolean }>('/api/ai/memory/stop', { method: 'POST' });
}

// An explicit session choice takes priority, including an explicit opt-out.
// Never serialize the inventory, source metadata, or saved originals.
export function memoryRequest(override?: string, overrideEffort?: string, defaultRoute?: string | null) {
  const local = memorySettings();
  // Full attachment is independent of the extraction model. A chat's
  // explicit opt-in uses the extraction route configured in settings.
  if (override === 'all') override = defaultRoute !== undefined || !local.route ? 'default' : local.route;
  const follow =
    override === 'default' ||
    (!override && local.enabled === true && (defaultRoute !== undefined || local.route === 'default'));
  const route = follow ? defaultRoute : (override ?? (local.enabled === true ? local.route : ''));
  if (!route || route === 'off') return { memoryAgent: undefined, memoryTarget: undefined };
  const choice = JSON.parse(route);
  if (!Array.isArray(choice) || choice.length !== 4 || !choice.every((v) => typeof v === 'string' && v))
    throw new Error('自动记忆模型不可用，请重新选择。');
  return {
    memoryAgent: JSON.stringify(choice.slice(0, 2)),
    memoryTarget: JSON.stringify(choice.slice(2)),
    memoryRules: local.rules,
    ...(follow
      ? { memoryDefault: true }
      : { memoryEffort: override && overrideEffort ? overrideEffort : local.effort }),
  };
}

type Report = {
  time?: number;
  status?: string;
  calls: number;
  inputTokens?: number;
  outputTokens?: number;
  cacheReadTokens?: number;
};
export function memoryReport() {
  return stored<Report>(reportKey(), { calls: 0 });
}
export function reportMemory(session: string, event: Record<string, unknown>) {
  const report = memoryReport();
  const usage = event.usage as Record<string, unknown> | undefined;
  const ids = Array.isArray(event.ids) ? event.ids : [];
  report.status = event.stopped
    ? '已停止'
    : event.invalid
      ? '提取结果无效'
      : event.skipped
        ? '跳过本轮'
        : event.failed
          ? '检查失败'
          : ids.length
            ? '新增 ' + ids.length + ' 条'
            : '没有新记忆';
  report.time = Date.now();
  if (!event.skipped) {
    for (const field of ['inputTokens', 'outputTokens', 'cacheReadTokens'] as const) {
      const n = usage?.[field];
      if (typeof n === 'number' && (!report.calls || report[field] != null))
        report[field] = (report[field] ?? 0) + n;
      else delete report[field];
    }
    report.calls++;
  }
  try {
    write(reportKey(), report);
    for (const id of ids)
      if (typeof id === 'string' && /^\d+$/.test(id))
        saveLocalMemory(id, { ...localMemory(id), automatic: true, session, source: '自动记忆' });
  } catch {
    /* Optional receipts must not turn a saved answer into an error. */
  }
}

export type Write = { id: string; data: MemoryData | null; revision?: string };
export function writeMemories(writes: Write[]) {
  return requestJson<{ revisions: Record<string, string> }>('/api/reading-data/memories/change', {
    method: 'POST',
    body: JSON.stringify({ writes }),
  });
}
const pendingPrefix = 'pending-personal-merge.';
export function pendingMerges() {
  try {
    return cloudState
      .keys()
      .filter((key) => inLibrary(key, pendingPrefix))
      .map((key) => ({
        key,
        originals: stored<LocalMemory>(key, {}).originals ?? [],
      }));
  } catch {
    return [];
  }
}
export function clearPending(key: string) {
  if (inLibrary(key, pendingPrefix)) write(key, undefined);
}
// Save the originals before asking the cloud to remove them. If a browser
// closes or the acknowledgement is lost, the reader can still recover them.
export function mergeReceipt(items: MemoryItem[], local: LocalMemory) {
  const receipt = {
    ...local,
    originals: items.map((item) => ({ id: item.id, data: item.data, local: localMemory(item.id) })),
  };
  const key = libraryStorageKey(pendingPrefix + crypto.getRandomValues(new Uint32Array(2)).join('-'));
  const bytes = new TextEncoder().encode(
    JSON.stringify(items.map(({ id, data, revision }) => ({ id, data, revision }))),
  ).length;
  if (items.length > 500 || bytes > 1024 * 1024 - 256)
    throw new Error('记录过多，请分批合并以便保存撤回记录。');
  try {
    write(key, receipt);
  } catch {
    throw new Error('无法将合并前的撤回记录保存到云库。');
  }
  return { key, receipt };
}
export function rejectedMerge(merge: ReturnType<typeof mergeReceipt>, error: unknown) {
  if (error instanceof ApiError && error.status >= 400 && error.status < 500) clearPending(merge.key);
}
export function finishMerge(
  id: string,
  merge: ReturnType<typeof mergeReceipt>,
  revisions: Record<string, string>,
) {
  const { key, receipt } = merge;
  if (!inLibrary(key, pendingPrefix)) return;
  const originals = receipt.originals.map((original) => ({ ...original, revision: revisions[original.id] }));
  saveLocalMemory(id, { ...receipt, originals });
  clearPending(key);
  forgetMemories(originals.filter((entry) => entry.id !== id).map((entry) => entry.id));
}
export async function restoreMemory(item: MemoryItem) {
  const originals = localMemory(item.id).originals;
  if (!originals?.length || originals.some((o) => !o.revision))
    throw new Error('合并结果缺少版本，请核对原记录。');
  const scope = settingsKey();
  // A proposal can reuse its first item ID. Manual merges use a fresh one.
  await writeMemories([
    ...originals.map((o) => ({
      id: o.id,
      data: o.data,
      revision: o.id === item.id ? item.revision : o.revision,
    })),
    ...(originals.some((o) => o.id === item.id)
      ? []
      : [{ id: item.id, data: null, revision: item.revision }]),
  ]);
  if (scope !== settingsKey()) return;
  if (!originals.some((o) => o.id === item.id)) saveLocalMemory(item.id);
  for (const entry of originals) saveLocalMemory(entry.id, entry.local);
}
