import { cloudState, resetCloudState } from '../api/cloudState';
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
const enabled = { enabled: true, route: model.route, rules: 'candidate only', effort: 'low' };
const turn = { sessionId: 's', revision: 1, messages: [{ role: 'user', content: 'I prefer examples.' }] };
function mockStream() {
  const bodies: Record<string, unknown>[] = [];
  vi.stubGlobal('fetch', async (_: string, options: RequestInit) => {
    bodies.push(JSON.parse(options.body as string));
    return new Response('event: done\ndata: {"text":"saved"}\n\n');
  });
  return bodies;
}
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
});
it('defaults off, binds to the chosen endpoint and respects an explicit opt-out', () => {
  expect(memorySettings()).toEqual(memoryDefaults);
  expect(memoryRequest().memoryAgent).toBeUndefined();
  expect(memoryRequest(model.route)).toMatchObject({
    memoryAgent: '["agent","extract"]',
    memoryTarget: '["http://127.0.0.1:1/v1","openai"]',
  });
  saveMemorySettings(enabled);
  expect(cloudState.getItem(settingsKey())).not.toContain('never-put');
  expect(memoryRequest()).toMatchObject({ memoryRules: enabled.rules, memoryEffort: 'low' });
  expect(memoryRequest('off').memoryAgent).toBeUndefined();
  expect(() => memoryRequest('["agent","extract"]')).toThrow();
  cloudState.setItem(settingsKey(), 'corrupt');
  expect(memoryRequest().memoryAgent).toBeUndefined();
});
it('never sends the archive or local sources, skips ineligible turns, and blocks paused selections at send time', async () => {
  const bodies = mockStream();
  saveMemorySettings(enabled);
  saveLocalMemory('1', { source: 'private origin' });
  saveLocalMemory('2', { paused: true, source: 'private inactive' });
  const memory = { id: '1', text: 'only this' };
  await api.streamAiChat({ ...turn, memory }, {});
  expect(lastUsed('s')).toEqual(['1']);
  expect(bodies[0].memory).toEqual(memory);
  await expect(
    api.streamAiChat({ ...turn, memory, additionalMemories: [{ id: '2', text: 'secret' }] }, {}),
  ).rejects.toThrow('暂停');
  for (const options of [
    { selectedText: 'quote' },
    { sendImage: true },
    { retryMessageId: 'reply' },
    { memoryAgent: 'off' },
    { thought: { operationId: 'op', cfi: 'loc' } },
    { revision: undefined },
  ])
    await api.streamAiChat({ ...turn, ...options }, {});
  expect(lastUsed('s')).toEqual([]);
  expect(bodies).toHaveLength(7);
  for (const body of bodies) {
    expect(body).not.toHaveProperty('memoryAgent');
    expect(body).not.toHaveProperty('memoryRules');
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
  expect(memorySettings()).toEqual(enabled);
  expect(memoryReport()).toMatchObject({ calls: 2, inputTokens: 4 });
  await api.logout();
});
it('restores a proposal reusing its first ID and keeps edited revisions and tombstones separate', async () => {
  const items: MemoryItem[] = ['1', '2'].map((id) => ({ id, data: { text: 'item ' + id, tags: [id] } }));
  saveLocalMemory('1', { source: 'original-1', paused: true });
  saveLocalMemory('2', { source: 'original-2' });
  const receipt = mergeReceipt(items, { source: 'merged' });
  finishMerge('2', receipt, { '1': 'deleted', '2': 'merged' });
  const merged = { id: '2', data: { text: 'edited', tags: [] }, revision: 'edited' };
  vi.stubGlobal('fetch', async () => Response.json({ error: 'memory_changed' }, { status: 409 }));
  await expect(restoreMemory(merged)).rejects.toMatchObject({ status: 409 });
  expect(localMemory('2').originals).toHaveLength(2);
  const post = vi.fn(async (_: string, _init: RequestInit) => Response.json({ revisions: {} }));
  vi.stubGlobal('fetch', post);
  await restoreMemory(merged);
  expect(JSON.parse(post.mock.calls[0][1].body as string)).toEqual({
    writes: [
      { ...items[0], revision: 'deleted' },
      { ...items[1], revision: 'edited' },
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
  expect(memoryRequest(models[1].route).memoryTarget).toEqual('["http://127.0.0.1:1/v1","responses"]');
  expect(JSON.stringify(models)).not.toContain('private-key');
});

it('applies effort to the chosen session model only, stripping it from ineligible requests', async () => {
  const bodies = mockStream();
  saveMemorySettings({ ...enabled, enabled: false });
  const explicit = { ...turn, memoryAgent: model.route, memoryEffort: 'high' };
  await api.streamAiChat(explicit, {});
  expect(bodies[0]).toMatchObject({
    memoryAgent: '["agent","extract"]',
    memoryTarget: '["http://127.0.0.1:1/v1","openai"]',
    memoryEffort: 'high',
  });
  expect(memorySettings()).toEqual({ ...enabled, enabled: false });
  for (const exception of [{ selectedText: 'excerpt' }, { revision: undefined }, { memoryAgent: 'off' },
    { sendImage: true }, { retryMessageId: 'old' }, { memoryAgent: undefined }]) {
    await api.streamAiChat({ ...explicit, ...exception }, {});
    expect(JSON.stringify(bodies.at(-1))).not.toContain('memory');
  }
});
