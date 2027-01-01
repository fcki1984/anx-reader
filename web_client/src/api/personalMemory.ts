import { cloudState, isCloudBound, snapshotReceiver } from './cloudState';
import { connectionEpoch } from './cloudConnection';
import { refreshWebState } from './webStateApi';
import { ApiError, currentDeviceId, libraryStorageKey, requestJson } from './client';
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
  corrected?: boolean;
  edited?: boolean;
  manual?: boolean;
  fact?: string;
  sourceRevision?: number;
  originals?: { id: string; data: MemoryData; local: LocalMemory; revision?: string }[];
};
export const memoryDefaults = { enabled: false, attachAll: false, scope: '', route: '', rules: '', effort: 'auto' };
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

export type MemoryPair = { automatic: MemoryItem; existing: MemoryItem; score: number };

// Review lexical overlap only. An opposite preference can use nearly the
// same words, so only a reader can decide whether to combine these records.
function overlap(a: ReturnType<typeof memoryFeatures>, b: ReturnType<typeof memoryFeatures>) {
  if (a.compact && a.compact === b.compact) return 1;
  const smaller = a.compact.length <= b.compact.length ? a.compact : b.compact;
  if (smaller.length < 8) return 0;
  if (smaller.length >= 12 && (a.compact.includes(b.compact) || b.compact.includes(a.compact))) return 1;
  const length = Math.max(7, Math.ceil(smaller.length * 0.65));
  if (length <= 16) {
    for (let start = 0; start + length <= smaller.length; start++) {
      const phrase = smaller.slice(start, start + length);
      if (a.compact.includes(phrase) && b.compact.includes(phrase)) return 1;
    }
  }
  let common = 0;
  const [few, many] = a.features.size < b.features.size ? [a.features, b.features] : [b.features, a.features];
  for (const feature of few) if (many.has(feature)) common++;
  return 2 * common / (few.size + many.size || 1);
}

// Visit each eligible pair at most once. Indexing the shared features skips
// unrelated text and the iterator lets the panel show further matches on demand.
export function* memoryPairReview(items: MemoryItem[]): Generator<MemoryPair> {
  const entries = items.filter(item => item.revision && !item.hasConflict);
  const automatic = (item: MemoryItem) => !!item.data.sources?.length;
  const candidates = entries.filter(automatic);
  if (!candidates.length) return;
  // Only a sourced record can be a candidate. Index these first so a
  // mostly manual library never compares each manual record to every other.
  const prior = new Map<string, number[]>();
  const features: ReturnType<typeof memoryFeatures>[] = [];
  for (const item of [...candidates, ...entries.filter(entry => !automatic(entry))]) {
    const current = memoryFeatures(item.data.text);
    if (!current.features.size && current.compact) current.features.add(current.compact);
    const matches = new Set<number>();
    for (const feature of current.features) {
      const seen = prior.get(feature);
      if (seen) for (const other of seen) matches.add(other);
      if (automatic(item)) {
        if (seen) seen.push(features.length);
        else prior.set(feature, [features.length]);
      }
    }
    for (const other of matches) {
      const candidate = candidates[other];
      if (item.id === candidate.id) continue;
      const score = overlap(current, features[other]);
      if (score >= 0.62) yield { automatic: candidate, existing: item, score };
    }
    if (automatic(item)) features.push(current);
  }
}

export function similarMemoryPairs(items: MemoryItem[]) {
  return [...memoryPairReview(items)].sort((a, b) => b.score - a.score);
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
  forgetReferences(remove);
}

function forgetReferences(remove: Set<string>) {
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
    ? [...new Set(receipt.ids.filter((id) => typeof id === 'string' && id.length > 0))]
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
export function hasLegacyMemoryRefusal() {
  return cloudState.keys().some((key) =>
    key.startsWith('["chat-tools-v1.') && inLibrary(key, 'chat-tools-v1.') &&
    stored<{ memoryAgent?: string }>(key, {}).memoryAgent === 'off',
  );
}
export function previewMemories(signal?: AbortSignal) {
  return requestJson<{ items: { id: string; text: string }[] }>('/api/ai/memory/preview', { signal });
}

export function saveMemorySettings(values: Omit<typeof memoryDefaults, 'attachAll' | 'scope'> & { attachAll?: boolean; scope?: string }) {
  write(settingsKey(), values);
}

export function stopPendingMemory() {
  return requestJson<{ ok: boolean }>('/api/ai/memory/stop', { method: 'POST' });
}

// Resolve only after cloud changes have flushed. A prior refusal stays in
// force until the reader changes and saves the library's memory switch.
export function memoryRequest(defaultRoute?: string | null, sessionId?: string, extract = true) {
  const local = memorySettings();
  if (local.enabled !== true) return {};
  if (sessionId && local.scope !== 'global') {
    const key = libraryStorageKey('chat-tools-v1.' + sessionId);
    if (stored<{ memoryAgent?: string }>(key, {}).memoryAgent === 'off') return {};
  }
  // Old extraction-only settings do not grant permission to attach the archive.
  const attachment = local.attachAll === true ? { memoryEnabled: true } : {};
  const follow = defaultRoute !== undefined || local.route === 'default';
  const route = follow ? defaultRoute : local.route;
  if (!extract || !route || route === 'off') return attachment;
  // A stale optional extractor must not block a question or silently switch
  // providers. The cloud still verifies the model and the separate consent.
  let choice: unknown;
  try { choice = JSON.parse(route); } catch { return attachment; }
  if (!Array.isArray(choice) || choice.length !== 4 || !choice.every((v) => typeof v === 'string' && v.trim()))
    return attachment;
  return {
    ...attachment,
    memoryAgent: JSON.stringify(choice.slice(0, 2)),
    memoryTarget: JSON.stringify(choice.slice(2)),
    memoryRules: local.rules,
    ...(follow ? { memoryDefault: true } : { memoryEffort: local.effort }),
  };
}

type Report = {
  time?: number;
  status?: string;
  added?: number;
  updated?: number;
  duplicates?: number;
  protected?: number;
  protectedIds?: string[];
  sessionId?: string;
  messageId?: string;
  calls: number;
  inputTokens?: number;
  outputTokens?: number;
  cacheReadTokens?: number;
};

function count(value: unknown) {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? value : 0;
}

function resultSummary(report: Report) {
  const parts: string[] = [];
  if (count(report.added)) parts.push('新增 ' + report.added + ' 条');
  if (count(report.updated)) parts.push('更新 ' + report.updated + ' 条');
  if (count(report.duplicates)) parts.push('跳过 ' + report.duplicates + ' 条重复记忆');
  if (count(report.protected)) parts.push('有 ' + report.protected + ' 条可能冲突，保留原记忆');
  if (report.status) parts.push(report.status);
  return parts.join('、') || '没有新记忆';
}

export function memoryReport() {
  const report = stored<Report>(reportKey(), { calls: 0 });
  // New cloud reports contain counts. Older clients saved a text status only.
  return report.time ? { ...report, status: resultSummary(report) } : report;
}

export function reportMemory(session: string, event: Record<string, unknown>) {
  // For older servers that deliver the extraction result in the chat stream.
  // Usage is cumulative, but the result must only describe the latest check.
  const { calls, inputTokens, outputTokens, cacheReadTokens } = memoryReport();
  const report: Report = {
    time: Date.now(), calls, inputTokens, outputTokens, cacheReadTokens,
    sessionId: session,
    ...(typeof event.messageId === 'string' && { messageId: event.messageId }),
    ...(Array.isArray(event.protectedIds) && { protectedIds: event.protectedIds.filter(id => typeof id === 'string') }),
  };
  const usage = event.usage as Record<string, unknown> | undefined;
  const ids = Array.isArray(event.ids) ? event.ids : [];
  const updatedIds = Array.isArray(event.updatedIds) ? event.updatedIds : [];
  if (event.stopped) report.status = '已停止';
  else if (event.invalid) report.status = '提取结果无效';
  else if (event.skipped) report.status = typeof event.status === 'string' ? event.status : '跳过本轮';
  else if (event.failed) report.status = '检查失败';
  else {
    report.added = count(event.added ?? ids.length) || undefined;
    report.updated = count(event.updated ?? updatedIds.length) || undefined;
    report.duplicates = count(event.duplicates) || undefined;
    report.protected = count(event.protected) || undefined;
  }
  if (!event.skipped) {
    for (const field of ['inputTokens', 'outputTokens', 'cacheReadTokens'] as const) {
      const n = usage?.[field];
      if (typeof n === 'number' && (!report.calls || report[field] != null))
        report[field] = (report[field] ?? 0) + n;
      else delete report[field];
    }
    report.calls += count(usage?.requestCount) || 1;
  }
  try {
    write(reportKey(), report);
    if (report.status) return;
    for (const id of [...ids, ...updatedIds]) {
      if (typeof id !== 'string' || !/^\d+$/.test(id)) continue;
      const previous = localMemory(id);
      saveLocalMemory(id, { ...previous, automatic: true, session, source: previous.source || '自动记忆' });
    }
  } catch {
    /* Optional receipts must not turn a saved answer into an error. */
  }
}

export type Write = {
  id: string;
  data: MemoryData | null;
  revision?: string;
  previousLocal: LocalMemory;
  local: LocalMemory | null;
  restore?: boolean;
};

type ChangeReceipt = {
  revisions: Record<string, string>;
  locals: Record<string, LocalMemory | null>;
};

// Only the cloud can commit contents, flags and undo versions atomically.
// Never send a compensating PATCH based on a receipt from an older visit.
export async function writeMemories(writes: Write[]) {
  const scope = settingsKey();
  const epoch = connectionEpoch();
  const current = () => scope === settingsKey() && epoch === connectionEpoch();
  await cloudState.flush();
  if (!current()) throw new Error('书库已切换，请重新读取记忆。');
  const apply = snapshotReceiver();
  const bound = isCloudBound();
  const result = await requestJson<ChangeReceipt>('/api/reading-data/memories/change', {
    method: 'POST', headers: { 'X-Anx-Device': currentDeviceId() ?? '' },
    body: JSON.stringify({ writes }),
  }).catch(async error => {
    if (current() && error instanceof ApiError && error.status === 409) await refreshWebState();
    throw error;
  });
  if (!current()) throw new Error('书库已切换，请重新读取记忆。');
  if (writes.some(({ id, local }) => {
    const revision = result?.revisions?.[id];
    const saved = result?.locals?.[id];
    if (typeof revision !== 'string' || !revision) return true;
    if (local === null) return saved !== null;
    if (!saved || typeof saved !== 'object' || Array.isArray(saved)) return true;
    if (!local.originals?.length) return false;
    const history = saved.originals;
    return !Array.isArray(history) || history.length !== local.originals.length ||
      local.originals.some((previous, i) => history[i]?.id !== previous.id ||
        history[i].revision !== (result.revisions[previous.id] ?? previous.revision));
  })) {
    throw new Error('未收到完整的记忆保存回执，请重新读取云库后核对。');
  }
  const entries = Object.fromEntries(writes.map(({ id }) => [
    'personal-memory-v1.' + id, result.locals[id] === null ? null : JSON.stringify(result.locals[id]),
  ]));
  if (bound) {
    // A newer SSE update may have arrived after the POST started. A new
    // snapshot also reconciles unrelated edits pending in this tab.
    const changed = writes.some(({ id, previousLocal }) =>
      JSON.stringify(localMemory(id)) !== JSON.stringify(previousLocal));
    if (changed || !apply(entries)) await refreshWebState();
  } else {
    for (const { id } of writes) write(infoKey(id), result.locals[id]);
  }
  if (!current()) return;
  const forgotten = new Set(writes.filter(w => w.data === null).map(w => w.id));
  if (forgotten.size) forgetReferences(forgotten);
}

export type MemorySnapshot = { item: MemoryItem; local: LocalMemory };
export const memorySnapshot = (item: MemoryItem): MemorySnapshot => ({ item, local: localMemory(item.id) });
export function forgetWrite({ item, local }: MemorySnapshot): Write {
  return { id: item.id, revision: item.revision, data: null, previousLocal: local, local: null };
}

export async function saveMemory(
  id: string, previous: MemorySnapshot[], text: string, tags: string[], source: string, paused: boolean,
) {
  const editing = previous.length === 1;
  const first = editing ? previous[0] : undefined;
  // Merely opening the editor or pausing a memory must not turn it into
  // a manual correction or replace its earlier undo history.
  if (first && first.item.data.text === text && (first.local.source ?? '') === source &&
      first.item.data.tags.length === tags.length && first.item.data.tags.every((tag, i) => tag === tags[i])) {
    if (!!first.local.paused !== paused) saveLocalMemory(id, { ...first.local, paused });
    return;
  }
  const sources = [...new Map(
    previous.flatMap(({ item }) => item.data.sources ?? []).map(source => [
      JSON.stringify([source.sessionId, source.messageId]), source,
    ]),
  ).values()];
  const data = { text, tags, ...(sources.length && { sources }) };
  const local: LocalMemory = {
    manual: true, source, paused,
    ...(first?.local.session && { session: first.local.session }),
    ...(editing && { edited: true }),
    ...(previous.length && {
      originals: previous.map(({ item, local }) => ({ id: item.id, data: item.data, local, revision: item.revision })),
    }),
  };
  return writeMemories([
    { id, data, revision: first?.item.revision, local, previousLocal: first?.local ?? {} },
    ...(editing ? [] : previous.map(forgetWrite)),
  ]);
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
  if (receipt.originals.some(original => !revisions?.[original.id]))
    throw new Error('未收到完整的合并版本，请核对云库保留的原记录。');
  const originals = receipt.originals.map((original) => ({ ...original, revision: revisions[original.id] }));
  saveLocalMemory(id, { ...receipt, originals });
  clearPending(key);
  forgetMemories(originals.filter((entry) => entry.id !== id).map((entry) => entry.id));
}
export function canUndoChange(item: MemoryItem, local: LocalMemory) {
  const original = local.originals?.[0];
  return !!item.revision && !item.hasConflict && !!(local.corrected || local.edited) &&
    local.originals?.length === 1 && original?.id === item.id && original.revision === item.revision;
}

export async function restoreMemory(item: MemoryItem) {
  const local = localMemory(item.id);
  const { originals } = local;
  const single = local.corrected || local.edited;
  if (single && !canUndoChange(item, local))
    throw new Error('记忆已变化，请核对当前内容和原文。');
  if (item.hasConflict || !item.revision || !originals?.length || originals.some(o =>
    !o.revision || (o.id === item.id && o.revision !== item.revision)))
    throw new Error('记录已变化或缺少可撤回的版本，请核对原记录。');
  // The server replaces only first-level history revisions with the actual
  // new revisions. Earlier corrections remain independently reversible.
  const reuse = originals.some(o => o.id === item.id);
  await writeMemories([
    ...originals.map((o) => ({
      id: o.id,
      data: o.data,
      revision: o.id === item.id ? item.revision : o.revision,
      previousLocal: o.id === item.id ? local : {},
      local: o.local,
      restore: true,
    })),
    ...(reuse ? [] : [forgetWrite({ item, local })]),
  ]);
}
