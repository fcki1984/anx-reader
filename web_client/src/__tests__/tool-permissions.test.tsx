import { forgetSessionSettings } from '../api/sessionChoice';
import { cloudState, resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { memoryDefaults, settingsKey } from '../api/personalMemory';
import type { AiProviderConfig, CloudServicesConfig } from '../api/types';
import { conversationTools } from '../components/ReadingTools';
import { useToolPermissions, type ToolPermissions } from '../components/ToolPermissions';
import { testDraft } from '../components/ProviderDetails';

const provider: AiProviderConfig = {
  id: 'p',
  name: 'mock',
  model: 'reader',
  models: ['fast'],
  baseUrl: 'https://mock.invalid/v1',
  protocol: 'openai',
  modelProtocols: { fast: 'responses' },
  hasApiKey: true,
  apiKeys: [
    { id: 'a', enabled: true, hasApiKey: true },
    { id: 'off', enabled: false, hasApiKey: true },
  ],
};

afterEach(() => {
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('probes one explicitly enabled key at a pinned destination and omits unrelated credentials', () => {
  const check = (patch: Partial<AiProviderConfig>) => testDraft({ ...provider, ...patch }, provider, 'fast');
  expect(check({})).toEqual({
    model: 'fast',
    baseUrl: provider.baseUrl,
    protocol: 'openai',
    modelProtocol: 'responses',
    savedSlot: 'primary',
  });
  expect(check({ primaryEnabled: false })?.savedSlot).toBe('a');
  expect(
    check({ primaryEnabled: false, apiKeys: [{ id: 'off', enabled: true, hasApiKey: true }] }),
  ).toBeUndefined();
  expect(check({ apiKey: 'draft', apiKeys: [{ id: 'k', enabled: true, key: 'unused' }] })?.key).toBe('draft');
  expect(
    check({ primaryEnabled: false, apiKey: 'stopped', apiKeys: [{ id: 'k', enabled: true, key: 'new' }] })
      ?.key,
  ).toBe('new');
  expect(check({ enabled: false, apiKey: 'unused' })).toBeUndefined();
  expect(check({ baseUrl: 'https://other.invalid' })).toBeUndefined();
  expect(check({ modelProtocols: { fast: 'anthropic' } })).toBeUndefined();
  expect(check({ protocol: 'anthropic' })).toBeUndefined();
  expect(check({ baseUrl: provider.baseUrl + '?auth=bad', apiKey: 'unused' })).toBeUndefined();
  expect(check({ models: [] })).toBeUndefined();
});

it('book retrieval pins the selected model, address and effective protocol, without enabling web', () => {
  const config = (patch: Partial<AiProviderConfig>) =>
    ({
      ai: { providers: [{ ...provider, ...patch }], taskDefaults: { bookAgent: { id: 'p', model: 'fast' } } },
    }) as CloudServicesConfig;
  const selected = { searchBook: true };
  const range = { bookKey: 'book' };
  const sent = conversationTools(selected, config({}), range);
  expect(sent).toMatchObject({
    searchBook: true,
    bookDefault: true,
    bookAgent: JSON.stringify(['p', 'fast']),
    bookTarget: JSON.stringify([provider.baseUrl, 'responses']),
  });
  expect(sent).not.toHaveProperty('webSearch');
  for (const stale of [config({ models: [] }), config({ available: false }), config({ enabled: false })])
    expect(conversationTools(selected, stale, range)).toEqual(expect.stringContaining('子代理不可用'));
  expect(conversationTools(selected, undefined, range)).toContain('无法核对');
});

it('a library denial overrides saved or draft choices and thoughts never inherit positive defaults', () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const root = createRoot(document.createElement('main'));
  const defaults = libraryStorageKey('tool-defaults-v1');
  const session = libraryStorageKey('chat-tools-v1.test');
  cloudState.setItem(
    defaults,
    JSON.stringify({ calculator: true, search_book: true, search_web: true, current_time: false }),
  );
  cloudState.setItem(session, JSON.stringify({ calculator: false, current_time: true, search_web: true }));
  let state!: ToolPermissions;
  function Reader({ thought = false }: { thought?: boolean }) {
    state = useToolPermissions(thought ? '' : 'test', {
      book: true,
      thought,
      webUrl: 'https://search.invalid',
    });
    return state.controls;
  }
  try {
    act(() => root.render(<Reader />));
    expect(state.options.grants).toEqual([]);
    expect(state.options.searchBook).toBe(true);
    expect(state.options.webSearch).toBe('https://search.invalid');
    act(() => state.change({ ...state.options, webSearch: undefined }));
    act(() =>
      state.change({ ...state.options, grants: ['calculator'], webSearch: 'https://search.invalid' }),
    );
    expect(state.options.grants).toEqual(['calculator']);
    expect(cloudState.getItem(session)).toContain('search.invalid');
    expect(localStorage.getItem(session)).toBeNull();
    act(() => {
      cloudState.setItem(
        defaults,
        JSON.stringify({ calculator: false, search_web: false, search_book: true }),
      );
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: cloudState.keys() }));
    });
    expect(state.options.grants).toEqual(['current_time']);
    expect(state.options.webSearch).toBeUndefined();
    act(() => forgetSessionSettings(['test']));
    expect(cloudState.getItem(session)).toBeNull();
    expect(state.options.grants).toEqual([]);
    act(() => root.render(<Reader key="thought" thought />));
    expect(state.options.searchBook).toBe(false);
    expect(state.options.grants).toEqual([]);
    act(() => state.change({ ...state.options, searchBook: true }));
    expect(state.options.searchBook).toBe(true);
    act(() => {
      cloudState.setItem(defaults, 'broken');
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: cloudState.keys() }));
    });
    expect(state.allOff).toBe(true);
    expect(state.options.searchBook).toBe(false);
  } finally {
    act(() => root.unmount());
  }
});

it('accepts updated extraction rules while rechecking all memory grants before dispatch', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const root = createRoot(document.createElement('main'));
  const calls: Record<string, unknown>[] = [];
  vi.stubGlobal('fetch', async (path: string, init: RequestInit) => {
    expect(path).toBe('/api/ai/chat/stream');
    calls.push(JSON.parse(String(init.body)));
    return new Response('event: done\ndata: {"text":"saved"}\n\n');
  });
  const granted = { ...memoryDefaults, enabled: true, attachAll: true, scope: 'global' };
  cloudState.setItem(settingsKey(), JSON.stringify(granted));
  let state!: ToolPermissions;
  function Reader() {
    state = useToolPermissions('test', {});
    return null;
  }
  try {
    act(() => root.render(<Reader />));
    const pending = {
      sessionId: 'test',
      revision: 4,
      verifyTools: state.options.verifyTools,
      memoryDefaultRoute: JSON.stringify(['p', 'fast', provider.baseUrl, 'responses']),
      messages: [{ role: 'user', content: 'Synthetic question' }],
    };
    const newRules = { ...granted, rules: '合成规则', effort: 'high', route: 'default' };
    cloudState.setItem(settingsKey(), JSON.stringify(newRules));
    await api.streamAiChat(pending, {});
    expect(calls).toHaveLength(1);
    expect(calls[0]).toMatchObject({ memoryEnabled: true, memoryRules: '合成规则' });
    for (const change of [{ enabled: false }, { attachAll: false }, { scope: '' }]) {
      cloudState.setItem(settingsKey(), JSON.stringify({ ...newRules, ...change }));
      await expect(api.streamAiChat(pending, {})).rejects.toThrow('权限已变化');
    }
    cloudState.setItem(settingsKey(), 'unreadable');
    await expect(api.streamAiChat(pending, {})).rejects.toThrow('权限已变化');
    expect(calls).toHaveLength(1);
  } finally {
    act(() => root.unmount());
  }
});
