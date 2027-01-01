import { bindCloudState, cloudState, resetCloudState, snapshotReceiver } from '../api/cloudState';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import {
  finishMerge,
  pendingMerges,
  rejectedMerge,
  lastUsed,
  localMemory,
  memoryDefaults,
  memoryModels,
  memoryReport,
  memoryRequest,
  memorySettings,
  mergeReceipt,
  memorySnapshot,
  saveMemory,
  type LocalMemory,
  type Write,
  recordLastUse,
  reportMemory,
  restoreMemory,
  saveLocalMemory,
  saveMemorySettings,
  settingsKey,
  similarMemoryPairs,
  type MemoryItem,
} from '../api/personalMemory';

const [model] = memoryModels([
  {
    id: 'agent',
    model: 'extract',
    name: 'fixture',
    baseUrl: 'http://127.0.0.1:1/v1',
    protocol: 'openai',
    apiKey: 'never-put-me-in-storage',
  },
]);
const enabled = { enabled: true, attachAll: false, route: model.route, rules: 'candidate only', effort: 'low' };
const turn = { sessionId: 's', revision: 1, messages: [{ role: 'user', content: 'I prefer examples.' }] };
function mockStream() {
  const bodies: Record<string, unknown>[] = [];
  vi.stubGlobal('fetch', async (_: string, options: RequestInit) => {
    bodies.push(JSON.parse(options.body as string));
    return new Response('event: done\ndata: {"text":"saved"}\n\n');
  });
  return bodies;
}
// Simulate the cloud's atomic receipt. Only the first history step is
// rebound to the revision just written, and undo cannot lift a pause.
function changed(init: RequestInit, revisions: Record<string, string>) {
  const { writes } = JSON.parse(String(init.body)) as { writes: Write[] };
  const locals: Record<string, LocalMemory | null> = {};
  for (const { id, local, previousLocal, restore } of writes) {
    for (const original of local?.originals ?? []) {
      if (revisions[original.id]) original.revision = revisions[original.id];
    }
    if (restore && local && previousLocal.paused) local.paused = true;
    locals[id] = local;
  }
  return Response.json({ revisions, locals });
}
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
});
it('defaults off, binds to the chosen endpoint and never enables extraction from a route alone', () => {
  expect(memorySettings()).toEqual(memoryDefaults);
  expect(memoryRequest()).toEqual({});
  expect(memoryRequest(model.route)).toEqual({});
  saveMemorySettings(enabled);
  expect(memoryRequest()).toMatchObject({
    memoryAgent: '["agent","extract"]',
    memoryTarget: '["http://127.0.0.1:1/v1","openai"]',
  });
  expect(cloudState.getItem(settingsKey())).not.toContain('never-put');
  expect(memoryRequest()).toMatchObject({ memoryRules: enabled.rules, memoryEffort: 'low' });
  expect(memoryRequest()).not.toHaveProperty('memoryEnabled');
  expect(memoryRequest('["agent","extract"]')).toEqual({});
  cloudState.setItem(settingsKey(), 'corrupt');
  expect(memoryRequest()).toEqual({});
});
it('allows independent reader text beside attachments, never uploading the archive or local sources', async () => {
  const bodies = mockStream();
  saveMemorySettings({ ...enabled, attachAll: true });
  saveLocalMemory('1', { source: 'private origin' });
  saveLocalMemory('2', { paused: true, source: 'private inactive' });
  await api.streamAiChat({ ...turn, selectedText: 'excerpt' }, {});
  expect(lastUsed('s')).toEqual([]);
  expect(bodies[0].memoryEnabled).toBe(true);
  expect(bodies[0]).not.toHaveProperty('memory');
  expect(bodies[0]).not.toHaveProperty('additionalMemories');
  for (const options of [
    { selectedText: 'quote' },
    { sendImage: true },
    { retryMessageId: 'reply' },
    { pdfImagePage: 1 },
    { thought: { operationId: 'op', cfi: 'loc' } },
    { revision: undefined },
  ])
    await api.streamAiChat({ ...turn, ...options }, {});
  expect(lastUsed('s')).toEqual([]);
  expect(bodies).toHaveLength(7);
  for (const [index, body] of bodies.entries()) {
    if ([0, 1, 2, 4].includes(index)) {
      expect(body).toMatchObject({ memoryAgent: '["agent","extract"]', memoryRules: enabled.rules });
    } else {
      expect(body).not.toHaveProperty('memoryAgent');
      expect(body).not.toHaveProperty('memoryRules');
    }
    expect(body.memoryEnabled).toBe(true);
  }
  await api.streamAiChat(turn, {});
  expect(bodies.at(-1)).toMatchObject({ memoryAgent: '["agent","extract"]', memoryRules: enabled.rules });
  expect(JSON.stringify(bodies)).not.toMatch(/private|secret/);
});
it('separates permissions, provenance and usage between libraries and restore generations', async () => {
  let libraryId = 'a',
    generation = 'one';
  vi.stubGlobal('fetch', async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation }));
  await api.me();
  saveMemorySettings(enabled);
  reportMemory('s', { ids: ['11'], usage: { inputTokens: 3, outputTokens: 4 } });
  expect(localMemory('11')).toMatchObject({ session: 's', automatic: true });
  reportMemory('s', { skipped: true });
  expect(memoryReport()).toMatchObject({ calls: 1, inputTokens: 3, outputTokens: 4 });
  reportMemory('s', { failed: true, usage: { inputTokens: 1 } });
  expect(memoryReport().outputTokens).toBeUndefined();
  for ([libraryId, generation] of [
    ['b', 'one'],
    ['a', 'two'],
  ]) {
    await api.logout();
    await api.me();
    expect(memorySettings().enabled).toBe(false);
    expect(localMemory('11')).toEqual({});
    expect(memoryReport().calls).toBe(0);
  }
  generation = 'one';
  await api.logout();
  await api.me();
  expect(memorySettings()).toEqual({ ...memoryDefaults, ...enabled });
  expect(memoryReport()).toMatchObject({ calls: 2, inputTokens: 4 });
  await api.logout();
});
it('restores a proposal reusing its first ID and keeps edited revisions and tombstones separate', async () => {
  const items: MemoryItem[] = ['1', '2'].map((id) => ({ id, data: { text: 'item ' + id, tags: [id] } }));
  saveLocalMemory('1', { source: 'original-1', paused: true });
  saveLocalMemory('2', { source: 'original-2' });
  const receipt = mergeReceipt(items, { source: 'merged' });
  finishMerge('2', receipt, { '1': 'deleted', '2': 'merged' });
  const merged = { id: '2', data: { text: 'merged', tags: [] }, revision: 'merged' };
  await expect(restoreMemory({ ...merged, revision: 'edited' })).rejects.toThrow('变化');
  vi.stubGlobal('fetch', async () => Response.json({ error: 'memory_changed' }, { status: 409 }));
  await expect(restoreMemory(merged)).rejects.toMatchObject({ status: 409 });
  expect(localMemory('2').originals).toHaveLength(2);
  const post = vi.fn(async (_: string, init: RequestInit) => changed(init, { '1': 'restored1', '2': 'restored2' }));
  vi.stubGlobal('fetch', post);
  await restoreMemory(merged);
  expect(JSON.parse(post.mock.calls[0][1].body as string)).toMatchObject({
    writes: [
      { ...items[0], revision: 'deleted', restore: true, local: { source: 'original-1', paused: true } },
      { ...items[1], revision: 'merged', restore: true, local: { source: 'original-2' } },
    ],
  });
  expect(localMemory('1')).toEqual({ source: 'original-1', paused: true });
  expect(localMemory('2')).toEqual({ source: 'original-2' });
});

it('suggests a human-reviewed merge only for a similar automatically sourced preference', () => {
  const automatic: MemoryItem = {
    id: '20', revision: 'r20',
    data: {
      text: '我偏好清晰简短的解释，附一个例子。', tags: [],
      sources: [{ sessionId: 'session-1', messageId: 'question-1' }],
    },
  };
  const manual: MemoryItem = {
    id: '10', revision: 'r10', data: { text: '我喜欢清晰简短的解释。', tags: [] },
  };
  const unrelated: MemoryItem = {
    id: '11', revision: 'r11', data: { text: '我更想读带有详细背景的长篇讨论。', tags: [] },
  };
  const suggestions = similarMemoryPairs([automatic, manual, unrelated]);
  expect(suggestions).toHaveLength(1);
  expect(suggestions[0]).toMatchObject({ automatic, existing: manual });
  expect(similarMemoryPairs([manual, unrelated])).toEqual([]);
  expect(automatic.data.text).toContain('附一个例子');
  expect(manual.data.text).toBe('我喜欢清晰简短的解释。');
});
it('keeps uncertain merges recoverable, clears conflicts and checks undo storage before deleting anything', () => {
  const items = [{ id: '42', data: { text: 'not-yet-merged', tags: [] } }];
  const pending = mergeReceipt(items, {});
  rejectedMerge(pending, new TypeError('network'));
  expect(pendingMerges()[0].originals[0].data.text).toBe('not-yet-merged');
  rejectedMerge(pending, new ApiError(409, 'memory_changed', 'stale'));
  expect(cloudState.keys()).toEqual([]);
  vi.spyOn(cloudState, 'setItem').mockImplementation(() => {
    throw new Error('full');
  });
  expect(() => mergeReceipt(items, {})).toThrow('撤回记录');
});

it('omits unavailable models and binds the actual per-model protocol without copying credentials', () => {
  const agent = {
    id: 'fixture',
    name: 'fixture',
    model: 'chat',
    models: ['chat', 'remember'],
    protocol: 'openai' as const,
    modelProtocols: { remember: 'responses' as const },
    baseUrl: 'http://127.0.0.1:1/v1',
    apiKeys: [{ id: 'one', enabled: true, key: 'private-key' }],
  };
  const models = memoryModels([
    agent,
    { ...agent, id: 'disabled', enabled: false },
    { ...agent, id: 'missing', available: false },
  ]);
  expect(models).toHaveLength(2);
  saveMemorySettings({ ...enabled, route: models[1].route });
  expect(memoryRequest()).toHaveProperty('memoryTarget', '["http://127.0.0.1:1/v1","responses"]');
  expect(JSON.stringify(models)).not.toContain('private-key');
});

it('applies extraction effort only from library settings on eligible turns', async () => {
  const bodies = mockStream();
  saveMemorySettings({ ...enabled, effort: 'high' });
  await api.streamAiChat(turn, {});
  expect(bodies[0]).toMatchObject({
    memoryAgent: '["agent","extract"]',
    memoryTarget: '["http://127.0.0.1:1/v1","openai"]',
    memoryEffort: 'high',
  });
  for (const attachment of [{ selectedText: 'excerpt' }, { sendImage: true }, { pdfImagePage: 1 }]) {
    await api.streamAiChat({ ...turn, ...attachment }, {});
    expect(bodies.at(-1)).toMatchObject({ memoryAgent: '["agent","extract"]', memoryEffort: 'high' });
    expect(bodies.at(-1)).not.toHaveProperty('memoryEnabled');
  }
  for (const exception of [{ revision: undefined }, { retryMessageId: 'old' }]) {
    await api.streamAiChat({ ...turn, ...exception }, {});
    expect(JSON.stringify(bodies.at(-1))).not.toContain('memory');
  }
  saveMemorySettings({ ...enabled, enabled: false });
  await api.streamAiChat({ ...turn, memoryDefaultRoute: model.route }, {});
  expect(JSON.stringify(bodies.at(-1))).not.toContain('memory');
});

it('separates the latest memory result from aggregate usage and preserves source labels on updates', () => {
  saveLocalMemory('20', { session: 'earlier', automatic: true, source: '原来源' });
  const usage = { inputTokens: 10, outputTokens: 3, cacheReadTokens: 2 };
  reportMemory('new', { added: 1, ids: ['10'], updated: 1, updatedIds: ['20'], duplicates: 1, usage });
  expect(memoryReport()).toMatchObject({
    added: 1, updated: 1, duplicates: 1, status: '新增 1 条、更新 1 条、跳过 1 条重复记忆',
  });
  expect(localMemory('10')).toMatchObject({ automatic: true, session: 'new', source: '自动记忆' });
  expect(localMemory('20')).toEqual({ automatic: true, session: 'new', source: '原来源' });
  reportMemory('again', { added: 0, ids: [], updatedIds: ['20'], usage });
  expect(memoryReport()).toMatchObject({
    status: '更新 1 条', calls: 2, inputTokens: 20, outputTokens: 6, cacheReadTokens: 4,
  });
  expect(memoryReport()).not.toHaveProperty('added');
  expect(memoryReport()).not.toHaveProperty('duplicates');
  reportMemory('again', { skipped: true, stopped: true });
  expect(memoryReport()).toMatchObject({ status: '已停止', calls: 2, inputTokens: 20 });
  expect(memoryReport()).not.toHaveProperty('updated');
});

it('explains skipped duplicates and protected records even without additions', () => {
  reportMemory('s', { duplicates: 2 });
  expect(memoryReport().status).toBe('跳过 2 条重复记忆');
  reportMemory('s', { protected: 1, ids: [], added: 0 });
  expect(memoryReport().status).toBe('有 1 条可能冲突，保留原记忆');
  reportMemory('s', { failed: true });
  expect(memoryReport().status).toBe('检查失败');
  reportMemory('s', { added: 0, updated: 0, ids: [] });
  expect(memoryReport().status).toBe('没有新记忆');
});

it('retains the complete cloud receipt and merge originals past the former count and byte limits', () => {
  const sources = Array.from({ length: 28 }, (_, i) => ({ sessionId: 's', messageId: 'q-' + i }));
  const items = Array.from({ length: 505 }, (_, i) => ({
    id: String(1000 + i), revision: 'v' + i,
    data: { text: '长'.repeat(780) + String(i) + '末字', tags: [], ...(i === 0 && { sources }) },
  }));
  const ids = items.map(({ id }) => id);
  recordLastUse('large', [...ids, ids[0]], 'answer', 8);
  expect(lastUsed('large', 'answer')).toEqual(ids);
  expect(lastUsed('large')).toEqual(ids);
  const merge = mergeReceipt(items, { source: '手动合并' });
  expect(pendingMerges()[0].originals).toHaveLength(items.length);
  expect(pendingMerges()[0].originals[0].data.sources).toEqual(sources);
  expect(merge.receipt.originals.at(-1)?.data.text).toBe(items.at(-1)!.data.text);
});

it('can review duplicates past the first 500 memories, beyond ten pairs, including short exact duplicates', () => {
  const source = [{ sessionId: 's', messageId: 'q' }];
  const item = (id: number, text: string, automatic = false): MemoryItem => ({
    id: String(id), revision: 'v' + id, data: { text, tags: [], ...(automatic && { sources: source }) },
  });
  const unrelated = Array.from({ length: 500 }, (_, i) => item(i, '不同 - ' + i));
  const tail = Array.from({ length: 17 }, (_, i) => item(600 + i, '长期偏好：分段回答示例 ' + i));
  const candidate = item(800, '长期偏好：分段回答示例 30', true);
  const pairs = similarMemoryPairs([...unrelated, ...tail, candidate]);
  expect(pairs).toHaveLength(17);
  expect(pairs.every(pair => pair.automatic === candidate)).toBe(true);
  expect(similarMemoryPairs([item(1, '我爱猫'), item(2, '我爱猫', true)])).toHaveLength(1);
  expect(similarMemoryPairs([item(1, '要简洁'), item(2, '不要简洁', true)])).toHaveLength(0);
  expect(similarMemoryPairs([item(1, '我爱猫'), { ...item(2, '我爱猫', true), hasConflict: true }])).toHaveLength(0);
});

it('undoes automatic corrections one at a time using the actual revision returned for each restored version', async () => {
  const data = (id: string) => ({
    text: '第 ' + id + ' 版', tags: [id], sources: [{ sessionId: 's', messageId: 'q-' + id }],
  });
  const old = { source: '初版', automatic: true };
  const b = { id: '42', revision: 'v2', data: data('2') };
  const c = { id: '42', revision: 'v3', data: data('3') };
  const history = {
    ...old, corrected: true, originals: [{ id: '42', data: data('1'), revision: 'v2', local: old }],
  };
  saveLocalMemory(c.id, {
    automatic: true, paused: true, corrected: true,
    originals: [{ id: '42', data: b.data, revision: 'v3', local: history }],
  });
  const post = vi.fn(async (_: string, init: RequestInit) => {
    const { writes } = JSON.parse(String(init.body));
    return changed(init, { '42': writes[0].revision === 'v3' ? 'v4' : 'v5' });
  });
  vi.stubGlobal('fetch', post);
  await expect(restoreMemory({ ...c, revision: 'manual-edit' })).rejects.toThrow('变化');
  expect(post).not.toHaveBeenCalled();
  await restoreMemory(c);
  expect(localMemory('42')).toMatchObject({ corrected: true, paused: true, originals: [{ revision: 'v4' }] });
  await restoreMemory({ ...b, revision: 'v4' });
  expect(post.mock.calls.map(([, init]) => JSON.parse(String(init.body)).writes)).toMatchObject([
    [{ ...b, revision: 'v3', restore: true }], [{ id: '42', data: data('1'), revision: 'v4', restore: true }],
  ]);
  expect(localMemory('42')).toEqual({ ...old, paused: true });
});

it('never changes the main recipient when a stored extraction route stops parsing', () => {
  for (const route of ['garbled', '["agent","model"]', 'null', '[]']) {
    saveMemorySettings({ ...enabled, attachAll: true, route });
    expect(memoryRequest()).toEqual({ memoryEnabled: true });
    saveMemorySettings({ ...enabled, route });
    expect(memoryRequest()).toEqual({});
  }
});

it('saves long edits and their source history together, and strips active automatic flags only from the edited copy', async () => {
  const automatic = { source: '自动记忆', fact: 'opaque', automatic: true, session: 's', paused: true };
  const source = { sessionId: 's', messageId: 'source' };
  const initial = { id: '7', revision: 'a', data: { text: '先前内容', tags: ['old'], sources: [source] } };
  saveLocalMemory('7', automatic);
  const post = vi.fn(async (_: string, init: RequestInit) => changed(init, { '7': 'b' }));
  vi.stubGlobal('fetch', post);
  const text = '很长的偏好'.repeat(420) + '末字';
  const label = '说明'.repeat(130);
  await saveMemory('7', [memorySnapshot(initial)], text, ['更新'], label, true);
  expect(post).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(post.mock.calls[0][1].body)).writes).toMatchObject([{
    id: '7', revision: 'a', previousLocal: automatic,
    data: { text, sources: [source] },
    local: { source: label, paused: true, edited: true, manual: true, originals: [{ data: initial.data, local: automatic }] },
  }]);
  expect(localMemory('7')).not.toHaveProperty('automatic');
  expect(localMemory('7')).not.toHaveProperty('fact');
  expect(localMemory('7').originals?.[0].revision).toBe('b');
  await restoreMemory({ ...initial, revision: 'b' });
  expect(localMemory('7')).toEqual(automatic);
});

it('merges more than 500 records with more than 20 distinct sources and undoes them using the exact tombstones', async () => {
  const items = Array.from({ length: 505 }, (_, i) => ({
    id: String(1000 + i), revision: 'old-' + i, data: {
      text: '恢复原文'.repeat(215) + i, tags: [], sources: [
        { sessionId: 's', messageId: 'unique-' + i }, { sessionId: 's', messageId: 'common' },
      ],
    },
  }));
  const post = vi.fn(async (_: string, init: RequestInit) => {
    const { writes } = JSON.parse(String(init.body)) as { writes: Write[] };
    return changed(init, Object.fromEntries(writes.map(({ id }) => [id, 'new-' + id])));
  });
  vi.stubGlobal('fetch', post);
  const data = { text: items.map(item => item.data.text).join('\n'), tags: [] };
  await saveMemory('8', items.map(memorySnapshot), data.text, [], '合并', false);
  const writes = JSON.parse(String(post.mock.calls[0][1].body)).writes;
  expect(writes).toHaveLength(506);
  expect(writes[0].data.text).toBe(data.text);
  expect(writes[0].data.sources).toHaveLength(506);
  expect(writes[0].data.sources.at(-1)).toEqual({ sessionId: 's', messageId: 'unique-504' });
  expect(writes[505]).toMatchObject({ id: '1504', data: null, local: null, revision: 'old-504' });
  expect(pendingMerges()).toHaveLength(0);
  expect(localMemory('8').originals).toHaveLength(505);
  await restoreMemory({ id: '8', revision: 'new-8', data });
  const undone = JSON.parse(String(post.mock.calls[1][1].body)).writes;
  expect(undone).toHaveLength(506);
  expect(undone[504]).toMatchObject({ ...items[504], revision: 'new-1504', restore: true });
  expect(undone[505]).toMatchObject({ id: '8', data: null, local: null, revision: 'new-8' });
  expect(localMemory('8')).toEqual({});
});

it('never accepts a partial version or metadata receipt, or replays an uncertain save', async () => {
  const original = { id: '72', revision: 'old', data: { text: '保留原来的记录', tags: [] } };
  const post = vi.fn(async () => Response.json({ revisions: { '72': 'new' }, locals: {} }));
  vi.stubGlobal('fetch', post);
  saveLocalMemory('72', { paused: true });
  await expect(saveMemory('72', [memorySnapshot(original)], '编辑', [], '', false)).rejects.toThrow('回执');
  expect(localMemory('72')).toEqual({ paused: true });
  expect(post).toHaveBeenCalledTimes(1);
});

it('includes a separate comparison in the usage totals of a legacy stream receipt', () => {
  reportMemory('s', { duplicates: 1, usage: { requestCount: 2, inputTokens: 38, outputTokens: 4 } });
  expect(memoryReport()).toMatchObject({ calls: 2, inputTokens: 38, outputTokens: 4 });
  reportMemory('s', { added: 1, usage: { requestCount: 0, inputTokens: 19, outputTokens: 2 } });
  expect(memoryReport()).toMatchObject({ calls: 3, inputTokens: 57, outputTokens: 6 });
});

it('preserves automatic provenance on an unchanged save or a pause-only change', async () => {
  const local = { source: '自动记忆', automatic: true, session: 'source', fact: 'opaque' };
  const entry = { id: '7', revision: 'v1', data: { text: '不改正文', tags: ['偏好'] } };
  saveLocalMemory(entry.id, local);
  const post = vi.fn(async (_: string, init: RequestInit) => changed(init, { '7': 'v2' }));
  vi.stubGlobal('fetch', post);
  for (const paused of [false, true]) {
    await saveMemory(entry.id, [memorySnapshot(entry)], entry.data.text, entry.data.tags, local.source, paused);
    expect(localMemory('7')).toEqual(paused ? { ...local, paused } : local);
  }
  expect(post).not.toHaveBeenCalled();
});

it('does not trust an edit receipt missing the exact version needed for undo', async () => {
  const entry = { id: '3', revision: 'old', data: { text: '原记录', tags: [] } };
  vi.stubGlobal('fetch', async (_: string, init: RequestInit) => Response.json({
    revisions: { '3': 'new' }, locals: { '3': JSON.parse(String(init.body)).writes[0].local },
  }));
  await expect(saveMemory('3', [memorySnapshot(entry)], '新记录', [], '', false)).rejects.toThrow('回执');
  expect(localMemory('3')).toEqual({});
});

it('does not send a second PATCH or overwrite a newer cloud event with a delayed atomic receipt', async () => {
  const identity = { deviceId: 'web', libraryId: 'isolated-memory', generation: 'one' };
  const duplicate = vi.fn();
  let resolve!: (value: Response) => void;
  let entered!: () => void;
  const started = new Promise<void>(ready => { entered = ready; });
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (url === '/api/auth/me') return Response.json(identity);
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    expect(url).toBe('/api/reading-data/memories/change');
    expect(new Headers(init.headers).get('X-Anx-Device')).toBe('web');
    entered();
    return new Promise<Response>(ready => { resolve = ready; });
  });
  await api.me();
  bindCloudState(identity, {}, duplicate);
  try {
    const save = saveMemory('17', [], '登记内容', [], '手工来源', false);
    await started;
    const updated = { source: '来自另一窗口', manual: true, paused: true };
    expect(snapshotReceiver()({ 'personal-memory-v1.17': JSON.stringify(updated) })).toBe(true);
    resolve(Response.json({ revisions: { '17': 'v1' }, locals: { '17': { manual: true, source: '手工来源' } } }));
    await save;
    expect(localMemory('17')).toEqual(updated);
    expect(duplicate).not.toHaveBeenCalled();
  } finally {
    resetCloudState();
    await api.logout();
  }
});
