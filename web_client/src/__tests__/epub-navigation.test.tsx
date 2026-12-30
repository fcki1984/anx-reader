import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PageArrows } from '../reader/readerChrome';
import { acceptsPageKey, epubPageKey, useEpubNavigation } from '../reader/useEpubNavigation';
import type { FoliateBridge } from '../reader/foliateBridge';

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it('maps physical arrows for RTL but leaves logical controls and browser shortcuts intact', () => {
  expect(epubPageKey('ArrowRight', false)).toBe('next');
  expect(epubPageKey('ArrowRight', true)).toBe('prev');
  expect(epubPageKey('ArrowLeft', true)).toBe('next');
  expect(epubPageKey('PageDown', true)).toBe('next');
  expect(epubPageKey(' ', true)).toBe('next');
  expect(acceptsPageKey(new KeyboardEvent('keydown', { key: 'ArrowRight', shiftKey: true }))).toBe(false);
  for (const tag of ['button', 'input', 'textarea', 'select', 'aside']) {
    const target = document.createElement(tag);
    const key = new KeyboardEvent('keydown', { key: 'ArrowRight' });
    target.dispatchEvent(key);
    expect(acceptsPageKey(key)).toBe(false);
  }
});

it('keeps marks, navigation and pinned controls local to their own pane', async () => {
  const container = document.createElement('div');
  const root = createRoot(container);
  const fake = () => ({
    nextPage: vi.fn(), prevPage: vi.fn(), clearSelection: vi.fn(async () => {}),
  });
  const calls = [fake(), fake()];
  const state: ReturnType<typeof useEpubNavigation>[] = [];
  function Pane({ index, locked }: { index: number; locked: boolean }) {
    const bridge = { current: calls[index] as unknown as FoliateBridge };
    const nav = state[index] = useEpubNavigation({
      bridge, swap: false, locked, blocked: false, reference: !!index,
    });
    return <section {...nav.rootProps}>
      {nav.handle}
      {nav.visible && <header {...nav.toolbarProps}>Tools</header>}
      <PageArrows edge={nav.edge} rtl={nav.rtl} onPrevious={nav.prev} onNext={nav.next} />
    </section>;
  }
  const render = (locked: boolean) => root.render(<><Pane index={0} locked={locked} /><Pane index={1} locked={false} /></>);
  const run = async (fn: () => void) => act(async () => { fn(); });
  const advance = (ms: number) => run(() => vi.advanceTimersByTime(ms));
  try {
    await run(() => render(true));
    await advance(3200);
    expect(state.map(nav => nav.visible)).toEqual([true, false]);
    await run(() => render(false));
    await run(() => state[1].events.onReaderPointer({ top: true, edge: null }));
    expect(state[1].visible).toBe(true);
    const handle = container.querySelectorAll<HTMLButtonElement>('.reader-toolbar-handle')[1];
    await run(() => handle.click());
    await run(() => state[1].events.onReaderPointer({ top: false, edge: 'right' }));
    await advance(3200);
    expect(state.map(nav => nav.visible)).toEqual([false, true]);
    expect(handle.getAttribute('aria-pressed')).toBe('true');
    await run(() => state[1].events.onBookDirection(true));
    const arrow = container.querySelector<HTMLButtonElement>('[data-visible=true]')!;
    expect(arrow.title).toBe('上一页');
    await run(() => state[1].events.onWordSelection(true));
    await run(() => arrow.click());
    expect(calls[1].clearSelection).toHaveBeenCalledOnce();
    expect(calls[1].prevPage).not.toHaveBeenCalled();
    await run(() => arrow.click());
    expect(calls[1].prevPage).toHaveBeenCalledOnce();
    expect(calls[0].prevPage).not.toHaveBeenCalled();
    await run(() => handle.click());
    expect(state[1].visible).toBe(false);
    expect(state[1].pinned).toBe(false);
  } finally { await run(() => root.unmount()); }
});
