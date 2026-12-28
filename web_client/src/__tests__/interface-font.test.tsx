import { webcrypto } from 'node:crypto';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { fontId, readerFonts } from '../theme/fonts';
import { appearancePrefs } from '../theme/ThemeContext';
import { useInterfaceFont } from '../theme/useInterfaceFont';

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('shares reader font identities, but keeps system, book and interface choices separate', async () => {
  vi.stubGlobal('crypto', webcrypto);
  const bundled = await fontId('SourceHanSerifSC-Regular.otf');
  expect(bundled).toBe('anxFont_431a23c09480');
  expect(appearancePrefs({}, { interfaceFont: bundled }, {}).interfaceFont).toBe(bundled);
  for (const value of ['book', 'system', '../private.otf', 'https://other.invalid']) {
    expect(appearancePrefs({ interfaceFont: bundled }, { interfaceFont: value }, {}).interfaceFont)
      .toBe('system');
  }
  const custom = { name: '手写体.woff', sha256: 'a'.repeat(64) };
  const replaced = { ...custom, sha256: 'b'.repeat(64) };
  expect(readerFonts([custom])[1].url).not.toBe(readerFonts([replaced])[1].url);
  expect(await fontId(custom.name)).toBe(await fontId(replaced.name));
});

it('discards late decodes, falls back on removal and releases the active face on sign-out', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fonts = new Set<FontFace>();
  const original = Object.getOwnPropertyDescriptor(document, 'fonts');
  Object.defineProperty(document, 'fonts', { configurable: true, value: fonts });
  const pending: (() => void)[] = [];
  vi.stubGlobal('FontFace', class {
    constructor(readonly family: string) {}
    load() {
      return new Promise((resolve) => pending.push(() => resolve(this)));
    }
  });
  const request = vi.fn(async () => new Response('synthetic font'));
  vi.stubGlobal('fetch', request);
  const root = createRoot(document.createElement('main'));
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  const key = ['assets', 'font'];
  const options = ['one', 'two'].map((id) => ({ id, url: '/api/assets/font/' + id }));
  client.setQueryData(key, { items: [], options });
  const css = () => document.documentElement.style.getPropertyValue('--anx-ui-font');
  function App({ id }: { id: string }) {
    return useInterfaceFont(id).status;
  }
  const show = (id: string) => act(async () => {
    root.render(<QueryClientProvider client={client}><App id={id} /></QueryClientProvider>);
  });
  try {
    await show('system');
    expect(request).not.toHaveBeenCalled();
    await show('one');
    await show('two');
    await act(async () => pending[1]());
    const selected = css();
    expect(selected).toMatch(/^AnxUI/);
    await act(async () => pending[0]());
    expect(css()).toBe(selected);
    expect(fonts.size).toBe(1);
    client.setQueryData(key, { items: [], options: [options[0]] });
    await show('two');
    expect(css()).toBe('');
    expect(fonts.size).toBe(0);
    await show('one');
    await act(async () => pending[2]());
    expect(fonts.size).toBe(1);
  } finally {
    act(() => root.unmount());
    client.clear();
    if (original) Object.defineProperty(document, 'fonts', original);
    else Reflect.deleteProperty(document, 'fonts');
  }
  expect(css()).toBe('');
  expect(fonts.size).toBe(0);
});
