import { ApiError, libraryStorageKey, requestJson } from './client';
import type { ReadingDataItem } from './types';
export { modelTargets as memoryModels } from './optionalModels';

export type MemoryData = { text: string; tags: string[] };
export type MemoryItem = ReadingDataItem<MemoryData>;
export type LocalMemory = {
  source?: string;
  session?: string;
  paused?: boolean;
  automatic?: boolean;
  originals?: { id: string; data: MemoryData; local: LocalMemory; revision?: string }[];
};
export const memoryDefaults = { enabled: false, route: '', rules: '', effort: 'auto' };
export const memoryEvent = 'anx:personal-memory';
export const settingsKey = () => libraryStorageKey('auto-memory-v1');
const infoKey = (id: string) => libraryStorageKey('personal-memory-v1.' + id);
const reportKey = () => libraryStorageKey('personal-memory-report-v1');
function stored<T>(key: string, initial: T): T {
  try {
    const value = JSON.parse(localStorage.getItem(key) ?? 'null');
    return value && typeof value === 'object' && !Array.isArray(value) ? value : initial;
  } catch {
    return initial;
  }
}
function write(key: string, value: unknown) {
  if (value) localStorage.setItem(key, JSON.stringify(value));
  else localStorage.removeItem(key);
  window.dispatchEvent(new Event(memoryEvent));
}
export function localMemory(id: string) {
  return stored<LocalMemory>(infoKey(id), {});
}
export function saveLocalMemory(id: string, value?: LocalMemory) {
  write(infoKey(id), value);
}
const lastKey = (session: string) => libraryStorageKey('personal-memory-last.' + session);
type Receipt = { ids?: string[]; messageId?: string; revision?: number };
export function lastUsed(session: string, messageId?: string) {
  const receipt = stored<Receipt>(lastKey(session), {});
  // Older receipts can still be inspected from the session's manual filter.
  // They cannot identify an answer or a branch in the conversation.
  if (!session || (messageId !== undefined && (!messageId || receipt.messageId !== messageId))) return [];
  return Array.isArray(receipt.ids)
    ? [...new Set(receipt.ids.filter((id) => typeof id === 'string' && id.length > 0))].slice(0, 10)
    : [];
}
export function recordLastUse(session: string, ids: string[], messageId?: string, revision?: number) {
  try {
    if (!session) return;
    const key = lastKey(session);
    const previous = stored<Receipt>(key, {});
    if (revision && previous.revision && revision < previous.revision) return;
    if (ids.length) write(key, { ids, messageId, revision });
    else if (previous.ids?.length || previous.revision) {
      // Do not let an older stream restore the badge after a newer answer
      // used no memories. No message content is kept in this receipt.
      write(key, revision ? { revision } : undefined);
    }
  } catch {
    // The answer is already saved even if the local record cannot be stored.
  }
}
export function memorySettings() {
  return { ...memoryDefaults, ...stored(settingsKey(), memoryDefaults) };
}
export function saveMemorySettings(values: typeof memoryDefaults) {
  write(settingsKey(), values);
}

export function stopPendingMemory() {
  return requestJson<{ ok: boolean }>('/api/ai/memory/stop', { method: 'POST' });
}

// An explicit session choice takes priority, including an explicit opt-out.
// Never serialize the browser's inventory, local sources, or saved originals.
export function memoryRequest(override?: string, overrideEffort?: string, defaultRoute?: string | null) {
  const local = memorySettings();
  const follow = override === 'default' || (!override && local.enabled === true &&
    (defaultRoute !== undefined || local.route === 'default'));
  const route = follow ? defaultRoute : (override ?? (local.enabled === true ? local.route : ''));
  if (!route || route === 'off') return { memoryAgent: undefined, memoryTarget: undefined };
  const choice = JSON.parse(route);
  if (!Array.isArray(choice) || choice.length !== 4 || !choice.every((v) => typeof v === 'string' && v))
    throw new Error('自动记忆模型不可用，请重新选择。');
  return {
    memoryAgent: JSON.stringify(choice.slice(0, 2)),
    memoryTarget: JSON.stringify(choice.slice(2)),
    memoryRules: local.rules,
    ...(follow ? { memoryDefault: true } :
      { memoryEffort: override && overrideEffort ? overrideEffort : local.effort }),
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
    /* Optional local receipts must not turn a saved answer into an error. */
  }
}

export type Write = { id: string; data: MemoryData | null; revision?: string };
export function writeMemories(writes: Write[]) {
  return requestJson<{ revisions: Record<string, string> }>('/api/reading-data/memories/change', {
    method: 'POST',
    body: JSON.stringify({ writes }),
  });
}
const pendingPrefix = () => libraryStorageKey('pending-personal-merge') + '.';
export function pendingMerges() {
  const prefix = pendingPrefix();
  try {
    return Object.keys(localStorage)
      .filter((key) => key.startsWith(prefix))
      .map((key) => ({
        key,
        originals: stored<LocalMemory>(key, {}).originals ?? [],
      }));
  } catch {
    return [];
  }
}
export function clearPending(key: string) {
  if (key.startsWith(pendingPrefix())) write(key, undefined);
}
// Save the originals before asking the cloud to remove them. If a browser
// closes or the acknowledgement is lost, the reader can still recover them.
export function mergeReceipt(items: MemoryItem[], local: LocalMemory) {
  const receipt = {
    ...local,
    originals: items.map((item) => ({ id: item.id, data: item.data, local: localMemory(item.id) })),
  };
  const key = pendingPrefix() + crypto.getRandomValues(new Uint32Array(2)).join('-');
  const bytes = new TextEncoder().encode(
    JSON.stringify(items.map(({ id, data, revision }) => ({ id, data, revision }))),
  ).length;
  if (items.length > 500 || bytes > 1024 * 1024 - 256)
    throw new Error('记录过多，请分批合并以便保存撤回记录。');
  try {
    localStorage.setItem(key, JSON.stringify(receipt));
  } catch {
    throw new Error('浏览器空间不足，无法保存撤回记录。');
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
  if (!key.startsWith(pendingPrefix())) return;
  const originals = receipt.originals.map((original) => ({ ...original, revision: revisions[original.id] }));
  saveLocalMemory(id, { ...receipt, originals });
  clearPending(key);
  for (const entry of originals) if (entry.id !== id) saveLocalMemory(entry.id);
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
