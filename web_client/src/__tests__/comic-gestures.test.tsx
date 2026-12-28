import { act, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { stripBookmark, useComicGestures } from '../reader/useComicGestures';

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function reader() {
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('matchMedia', () => ({ matches: false }));
  const turn = vi.fn(),
    toggle = vi.fn();
  const host = document.createElement('div');
  const app = createRoot(host);
  function Reader({ scope }: { scope: string }) {
    const root = useRef<HTMLDivElement>(null),
      stage = useRef<HTMLDivElement>(null);
    const [zoom, saveZoom] = useState(1);
    const { edge, offset } = useComicGestures({
      root,
      stage,
      scope,
      strip: false,
      disabled: false,
      zoom,
      saveZoom,
      turn,
      toggle,
      canTurn: (direction) => direction > 0,
    });
    return (
      <div ref={root} data-edge={edge} data-offset={offset} data-zoom={zoom}>
        <div ref={stage} />
      </div>
    );
  }
  const render = (scope: string) => act(() => app.render(<Reader scope={scope} />));
  render('page 1');
  const el = host.firstElementChild as HTMLElement;
  Object.defineProperty(el, 'clientWidth', { value: 400 });
  el.setPointerCapture = vi.fn();
  function pointer(type: string, x: number, id = 1, y = 300) {
    act(() => {
      const event = new MouseEvent('pointer' + type, { clientX: x, clientY: y, bubbles: true });
      el.dispatchEvent(Object.assign(event, { pointerId: id, pointerType: 'touch' }));
    });
  }
  function tap(x: number) {
    pointer('down', x);
    pointer('up', x);
  }
  function wait(ms: number) {
    act(() => {
      vi.advanceTimersByTime(ms);
    });
  }
  return { el, turn, toggle, pointer, tap, wait, render, close: () => act(() => app.unmount()) };
}

it('previews valid directions only, rolls back a short return or cancellation, and settles once', () => {
  const { el, turn, toggle, pointer, wait, close } = reader();
  try {
    pointer('down', 200);
    pointer('move', 300);
    expect(el.dataset.offset).toBe('0');
    pointer('move', 100);
    expect(el.dataset.offset).toBe('-100');
    pointer('move', 160);
    pointer('up', 160);
    wait(250);
    pointer('down', 330);
    pointer('move', 140);
    pointer('cancel', 140);
    wait(250);
    expect(el.dataset.offset).toBe('0');
    expect(turn).not.toHaveBeenCalled();
    pointer('down', 330);
    pointer('move', 140);
    pointer('up', 140);
    wait(250);
    expect(turn.mock.calls).toEqual([[1]]);
    expect(toggle).not.toHaveBeenCalled();
  } finally {
    close();
  }
});

it('cancels edge feedback on double tap, pinch takeover, scope change and unmount', () => {
  const { el, turn, toggle, pointer, tap, wait, render, close } = reader();
  tap(360);
  expect(el.dataset.edge).toBe('1');
  wait(250);
  tap(360);
  expect(el.dataset.zoom).toBe('2');
  expect(el.scrollLeft).toBe(360);
  tap(200);
  tap(200);
  expect(el.dataset.zoom).toBe('1');
  tap(360);
  wait(70);
  pointer('down', 180);
  pointer('move', 120);
  pointer('down', 160, 2);
  expect(el.dataset.offset).toBe('0');
  pointer('move', 385, 2);
  pointer('up', 385, 2);
  pointer('move', 20);
  pointer('up', 20);
  wait(350);
  expect(el.dataset.zoom).toBe('5');
  tap(200);
  tap(200);
  tap(360);
  render('remote progress');
  wait(350);
  tap(360);
  act(() => {
    window.dispatchEvent(new Event('pagehide'));
  });
  wait(350);
  tap(360);
  close();
  wait(350);
  expect(turn).not.toHaveBeenCalled();
  expect(toggle).not.toHaveBeenCalled();
});

it('a second finger takes over even when pinch ends at original scale', () => {
  const { el, turn, toggle, pointer, tap, wait, close } = reader();
  try {
    pointer('down', 270);
    pointer('down', 150, 2);
    pointer('move', 200, 2);
    pointer('move', 150, 2);
    pointer('up', 150, 2);
    pointer('move', 40);
    pointer('up', 40);
    wait(350);
    expect(turn).not.toHaveBeenCalled();
    expect(toggle).not.toHaveBeenCalled();
    expect(el.dataset.zoom).toBe('1');
    tap(360);
    wait(299);
    expect(turn).not.toHaveBeenCalled();
    wait(1);
    expect(turn.mock.calls).toEqual([[1]]);
  } finally {
    close();
  }
});

it('pinching to 25% still allows swiping to the next page and double tapping to reset', () => {
  const { el, turn, pointer, tap, wait, close } = reader();
  try {
    pointer('down', 320);
    pointer('down', 80, 2);
    pointer('move', 300, 2);
    pointer('up', 300, 2);
    pointer('up', 320);
    expect(el.dataset.zoom).toBe('0.25');
    pointer('down', 330);
    pointer('move', 140);
    pointer('up', 140);
    wait(250);
    expect(turn.mock.calls).toEqual([[1]]);
    tap(200);
    tap(200);
    expect(el.dataset.zoom).toBe('1');
  } finally {
    close();
  }
});

it('keeps the same image point when zoom recycles more than a screen of strip tiles', () => {
  const focus = { page: 17, fraction: 0.9, y: 417 };
  const small = stripBookmark(focus, () => 29);
  expect(small.page).toBe(3);
  expect((focus.page - small.page + focus.fraction - small.fraction) * 29).toBeCloseTo(417);
  const reset = stripBookmark(focus, () => 117);
  expect(reset.page).toBe(14);
  expect((focus.page - reset.page + focus.fraction - reset.fraction) * 117).toBeCloseTo(417);
  expect(stripBookmark({ ...focus, page: 2 }, () => 29)).toMatchObject({ page: 1, fraction: 0 });
  expect(stripBookmark({ ...focus, y: 160 }, (n) => n === 17 ? 100 : 140))
    .toMatchObject({ page: 16, fraction: 0.5 });
});
