import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { useEpubStyle } from '../reader/useEpubStyle';

type Values = Record<string, unknown>;
const fixtures = vi.hoisted(() => ({
  assets: { options: [] },
  values: {} as Values,
  writes: [] as Values[],
  ack: undefined as (() => Promise<void>) | undefined,
}));
vi.mock('../api/client', () => ({
  api: { listAssets: async () => ({ items: [] }), listThemes: async () => ({ themes: [] }) },
  requestJson: async (_url: string, init?: RequestInit) => {
    if (init?.method === 'PATCH') {
      const body = JSON.parse(String(init.body));
      fixtures.writes.push(body);
      await fixtures.ack?.();
      const { _readingBase, ...changes } = body;
      Object.assign(fixtures.values, changes);
    }
    return { values: { ...fixtures.values }, conflicts: [] };
  },
}));
vi.mock('../theme/fonts', () => ({
  useFontAssets: () => ({ data: fixtures.assets }),
  digest: async () => 'synthetic', readerFonts: () => [], fontId: async () => 'synthetic',
}));
vi.mock('../theme/ThemeContext', () => ({
  useAnxTheme: () => ({ tokens: { paper: '#eeeeee', ink: '#111111' }, prefs: { paletteId: 'pine' } }),
}));

let reader: ReturnType<typeof useEpubStyle>;
let root: Root;
let client: QueryClient;
function Reader() {
  reader = useEpubStyle();
  return null;
}
async function waitFor(ready: () => boolean) {
  for (let i = 0; i < 80 && !ready(); i++) {
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 5)); });
  }
  expect(ready()).toBe(true);
}
beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  fixtures.values = { readStyle: '{"fontSize":1.5,"wordSpacing":0.4}', customCSSEnabled: true };
  fixtures.writes = [];
  fixtures.ack = undefined;
  root = createRoot(document.createElement('main'));
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  await act(async () => {
    root.render(<QueryClientProvider client={client}><Reader /></QueryClientProvider>);
  });
  await waitFor(() => reader.loaded);
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  vi.unstubAllGlobals();
});

it('serializes overlapping typography updates against the latest acknowledged nested value', async () => {
  expect(reader.cfg).toMatchObject({ fontSize: 1.5, customCSSEnabled: true });
  expect(fixtures.writes).toEqual([]);
  let release!: () => void;
  fixtures.ack = () => new Promise<void>((resolve) => { release = resolve; });
  act(() => reader.change({ fontSize: 1.8 }));
  let saving!: Promise<void>;
  await act(async () => { saving = reader.flush(); });
  await waitFor(() => fixtures.writes.length === 1);
  act(() => reader.change({ lineHeight: 2.4 }));
  expect(fixtures.writes).toHaveLength(1);
  fixtures.ack = undefined;
  await act(async () => { release(); await saving; });
  await waitFor(() => fixtures.writes.length === 2);
  expect(fixtures.writes[0]._readingBase).toEqual({ readStyle: '{"fontSize":1.5,"wordSpacing":0.4}' });
  expect(fixtures.writes[1]._readingBase).toEqual({ readStyle: fixtures.writes[0].readStyle });
  expect(JSON.parse(String(fixtures.writes[1].readStyle))).toEqual({
    fontSize: 1.8, wordSpacing: 0.4, lineHeight: 2.4,
  });
  expect(reader.cfg).toMatchObject({ fontSize: 1.8, lineHeight: 2.4 });
  expect(fixtures.writes.every((item) => !('customCSSEnabled' in item))).toBe(true);
});

it('discards an uncertain edit, shows the confirmed style and never retries on closing the reader', async () => {
  fixtures.ack = async () => { throw Error('unconfirmed write'); };
  act(() => reader.change({ fontSize: 2.2 }));
  await act(async () => { await reader.flush(); });
  await waitFor(() => reader.cfg.fontSize === 1.5 && !!reader.error);
  expect(reader.error).toContain('排版未保存');
  await act(async () => { await reader.flush(); await reader.reloadPreferences(); });
  expect(fixtures.writes).toHaveLength(1);
  expect(reader.cfg.fontSize).toBe(1.5);
  await act(async () => { root.render(null); });
  expect(fixtures.writes).toHaveLength(1);
});

it('a remote reset removes the old visual settings without re-uploading the defaults', async () => {
  fixtures.values = {};
  await act(async () => { await reader.reloadPreferences(); });
  await waitFor(() => !reader.cfg.customCSSEnabled);
  expect(reader.cfg.fontSize).toBe(1.4);
  expect(fixtures.writes).toEqual([]);
});
