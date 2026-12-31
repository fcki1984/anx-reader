import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { isPageWheel, pageStrip, pageWheel } from '../reader/pageGestures';
import { EpubEdge } from '../reader/readerChrome';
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

it('keeps marks, navigation and transient toolbars local to their own pane', async () => {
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
      {nav.reveal}
      {nav.visible && <header {...nav.toolbarProps}>Tools</header>}
      <EpubEdge pointerRef={nav.pointer} />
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
    const point = { x: 400, y: 12, width: 800, left: 80, right: 100, em: 20 };
    const right = { ...point, x: 741, y: 460 };
    await run(() => state[1].events.onReaderPointer(point));
    await advance(3200);
    expect(state.map(nav => nav.visible)).toEqual([false, true]);
    expect(container.querySelector('.reader-toolbar-handle')).toBeNull();
    await run(() => state[1].events.onReaderPointer(right));
    await advance(300);
    await run(() => state[1].events.onReaderPointer({ ...right, y: 500 }));
    await advance(200);
    expect(state[1].visible).toBe(false);
    const arrow = state[1].pointer.current!;
    expect(arrow.dataset.side).toBe('right');
    expect(arrow.style.width).toBe('60px');
    expect(arrow.style.getPropertyValue('--reader-pointer-y')).toBe('500px');
    expect(state[0].pointer.current!.dataset.side).toBeUndefined();
    await run(() => state[1].events.onReaderPointer({ ...right, x: 739 }));
    expect(arrow.dataset.side).toBeUndefined();
    await run(() => state[1].events.onReaderPointer({ ...right, atEnd: true }));
    expect(arrow.dataset.side).toBeUndefined();
    await run(() => state[1].events.onReaderPointer({ ...right, x: 1, atStart: true }));
    expect(arrow.dataset.side).toBeUndefined();
    await run(() => state[1].events.onBookDirection(true));
    await run(() => state[1].events.onReaderPointer({ ...right, atEnd: true }));
    expect(arrow.dataset.side).toBe('right');
    await run(() => state[1].events.onReaderPointer({ ...right, atStart: true }));
    expect(arrow.dataset.side).toBeUndefined();
    await run(() => state[1].events.onReaderPointer({ ...right, touch: true }));
    expect(arrow.dataset.side).toBeUndefined();
    await run(() => state[1].events.onWordSelection(true));
    await run(() => state[1].events.onReaderWheel({ deltaMode: 0, deltaY: 100 }));
    expect(calls[1].nextPage).not.toHaveBeenCalled();
    await run(() => state[1].events.onClick(right));
    expect(calls[1].clearSelection).toHaveBeenCalledOnce();
    expect(calls[1].prevPage).not.toHaveBeenCalled();
    await run(() => state[1].events.onClick(right));
    expect(calls[1].prevPage).toHaveBeenCalledOnce();
    expect(calls[0].prevPage).not.toHaveBeenCalled();
    await run(() => state[1].events.onClick({ ...point, touch: true }));
    expect(state[1].visible).toBe(true);
    await run(() => state[1].events.onClick({ ...point, y: 400, touch: true }));
    expect(state[1].visible).toBe(false);
  } finally { await run(() => root.unmount()); }
});

it('keeps two character widths or half a narrow margin beside the text', () => {
  expect(pageStrip(200, 21)).toBe(158);
  expect(pageStrip(60, 21)).toBe(30);
  expect(pageStrip(-5, 21)).toBe(0);
});

it('counts trackpad momentum once, accepts wheel notches and ignores modified or horizontal scroll', () => {
  const turn = pageWheel();
  const input = (deltaY: number, now: number, deltaMode = 0) => turn({ deltaMode, deltaY }, now);
  expect([10, 13, 26, 17, 7, 3].map((delta, i) => input(delta, i * 18))).toEqual([0, 0, 1, 0, 0, 0]);
  expect(input(42, 300)).toBe(1);
  expect(input(-39, 320)).toBe(-1);
  expect(input(100, 550)).toBe(1);
  expect(input(100, 584)).toBe(1);
  expect(input(-1, 670, 1)).toBe(-1);
  expect(turn({ deltaMode: 0, deltaY: 9 }, 900, true)).toBe(0);
  expect(input(30, 923)).toBe(0);
  expect(input(36, 1150)).toBe(1);
  for (const options of [{ ctrlKey: true }, { altKey: true }, { metaKey: true }, { shiftKey: true }, { deltaX: 120 }])
    expect(isPageWheel(new WheelEvent('wheel', { deltaY: 100, ...options }))).toBe(false);
});
