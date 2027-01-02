import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { cloudState, resetCloudState } from '../api/cloudState';
import { api, libraryStorageKey, outbox } from '../api/client';
import type { CloudBook } from '../api/types';
import { comicPrefs } from '../reader/ComicSettings';
import { ComicReaderView } from '../reader/ComicReaderView';
import { shelfPercent, shelfStatus } from '../utils/shelf';

let defaults: Record<string, unknown> = { comicDefaultLayout: 'pair' };
const savePreference = vi.fn(async () => true);
vi.mock('../reader/useBookPreferences', () => ({
  useBookPreferences: () => ({ ready: true, enabled: true, save: savePreference }),
}));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ ready: true, checked: true, values: defaults }),
}));

afterEach(() => {
  defaults = { comicDefaultLayout: 'pair' };
  savePreference.mockClear();
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
  localStorage.clear();
});

async function reader(page: number, total = 5, unread = false, previous?: Partial<CloudBook>, unsupportedImages?: Record<string, number>) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('ResizeObserver', class {
    constructor(private callback: () => void) {}
    observe(element: HTMLElement) {
      Object.defineProperties(element, {
        clientWidth: { configurable: true, value: 300 },
        clientHeight: { configurable: true, value: 600 },
      });
      this.callback();
    }
    disconnect() {}
  });
  const save = vi.spyOn(api, 'updateProgress').mockResolvedValue(undefined);
  const book = {
    bookKey: 'comic',
    format: 'cbz',
    fileSha256: 'edition',
    lastReadPosition: unread ? '' : `cbz:1:${page}:${total}:0`,
    readingPercentage: unread ? 0 : page / total,
    ...previous,
  } as CloudBook;
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  client.setQueryData(['comicManifest', book.bookKey, book.fileSha256], { pageCount: total, unsupportedImages });
  const host = document.createElement('div');
  const root = createRoot(host);
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <ComicReaderView book={book} initialCfiParam={null} />
      </MemoryRouter>
    </QueryClientProvider>,
  ));
  const image = (n: number, hidden = false) => host.querySelector<HTMLImageElement>(
    hidden ? `img[hidden][src*="/page/${n - 1}?"]` : `[data-comic-page="${n}"] img`,
  )!;
  const load = (img: HTMLImageElement, width = 90) => act(async () => {
    Object.defineProperties(img, {
      complete: { value: true }, naturalWidth: { value: width }, naturalHeight: { value: 120 },
    });
    img.dispatchEvent(new Event(width ? 'load' : 'error'));
  });
  const close = async () => {
    await act(async () => root.unmount());
    client.clear();
  };
  return { host, image, load, save, book, close };
}

it('discloses missing formats without renumbering pages or changing progress', async () => {
  const { host, close, save } = await reader(2, 5, false, undefined, { avif: 2, jxl: 1 });
  try {
    expect(host.textContent).toContain('3 张图片未显示');
    expect(host.textContent).toContain('AVIF × 2');
    expect(host.textContent).toContain('JXL × 1');
    await act(async () => host.querySelector<HTMLButtonElement>('[aria-label="关闭图片格式提醒"]')!.click());
    expect(host.textContent).not.toContain('张图片未显示');
    expect(save).not.toHaveBeenCalled();
  } finally { await close(); }
});

it('only the two displayed scans finish the final pair, not a loaded preload', async () => {
  const { host, image, load, save, book, close } = await reader(4);
  try {
    await load(image(4));
    await load(image(5, true));
    expect(image(5)).not.toBeNull();
    expect(save).not.toHaveBeenCalled();
    await load(image(5));
    expect(save).toHaveBeenCalledTimes(1);
    const saved = save.mock.calls[0][1];
    expect(saved).toMatchObject({ fileSha256: book.fileSha256, lastReadPosition: 'cbz:1:5:5:0', readingPercentage: 1 });
    expect(shelfStatus({ ...book, ...saved })).toBe('已读完');
    expect(shelfPercent({ ...book, ...saved })).toBe(100);
    expect(host.textContent).toContain('4–5 / 5 · 100%');
    await act(async () => { host.querySelector<HTMLButtonElement>('[title="上一页"]')!.click(); });
    await load(image(2, true));
    await load(image(3));
    await load(image(2));
    expect(save.mock.calls.at(-1)?.[1].lastReadPosition).toBe('cbz:1:3:5:0');
  } finally {
    await close();
  }
});

it.each(['broken', 'wide', 'even'])('does not finish a %s final pair', async (kind) => {
  const even = kind === 'even';
  const { image, load, save, close } = await reader(even ? 5 : 4, even ? 6 : 5);
  try {
    await load(image(even ? 5 : 4));
    await load(image(even ? 4 : 5, true), kind === 'wide' ? 200 : 90);
    if (kind === 'broken') await load(image(5), 0);
    if (even) await load(image(4));
    expect(save).not.toHaveBeenCalled();
  } finally {
    await close();
  }
});

it('an unread one-page comic finishes on its first successful display', async () => {
  const { image, load, save, close } = await reader(1, 1, true);
  try {
    expect(save).not.toHaveBeenCalled();
    await load(image(1));
    expect(save).toHaveBeenCalledTimes(1);
    expect(save.mock.calls[0][1].lastReadPosition).toBe('cbz:1:1:1:0');
  } finally {
    await close();
  }
});

it.each([[19, 20], [20, 20], [59, 59], [100, 100], [101, 100]])(
  'uses width %d from either default or per-book preferences as %d percent',
  (width, expected) => {
    expect(comicPrefs({ comicDefaultWidth: width }).comicDefaultWidth).toBe(expected);
  },
);

it('tracks an unread first image after it loads without publishing a page turn', async () => {
  const track = vi.spyOn(outbox, 'markPosition');
  const { image, load, save, close } = await reader(1, 5, true);
  try {
    expect(track).not.toHaveBeenCalled();
    await load(image(1));
    expect(track).toHaveBeenCalledWith(
      'comic', { fileSha256: 'edition', lastReadPosition: 'cbz:1:1:5:0', readingPercentage: 0.2 }, { first: true, accepts: expect.any(Function) },
    );
    expect(save).not.toHaveBeenCalled();
  } finally {
    await close();
  }
});

it('skips a broken left scan without demanding it again to save its readable mate', async () => {
  const { host, image, load, save, close } = await reader(3, 7);
  try {
    // Preload metadata can pair page 4 even if the display request fails.
    await load(image(4, true));
    await act(async () => { host.querySelector<HTMLButtonElement>('[title="下一页"]')!.click(); });
    await load(image(5, true));
    await load(image(5));
    await load(image(4), 0);
    expect(save).not.toHaveBeenCalled();
    const skip = [...host.querySelectorAll('button')].find((b) => b.textContent === '跳过此页');
    expect(skip).toBeTruthy();
    await act(async () => { skip!.click(); });
    expect(host.querySelector('[data-comic-page="4"]')).toBeNull();
    if (!image(5)?.complete) await load(image(5));
    expect(save.mock.calls.at(-1)?.[1].lastReadPosition).toBe('cbz:1:5:7:0');
    await act(async () => { host.querySelector<HTMLButtonElement>('[title="下一页"]')!.click(); });
    await load(image(6));
    await load(image(7, true));
    await load(image(7));
    expect(save.mock.calls.at(-1)?.[1].lastReadPosition).toBe('cbz:1:7:7:0');
  } finally { await close(); }
});

it.each(['ltr', 'rtl'])('shares both halves of a wide final page in %s reading order', async (mode) => {
  defaults = { comicDefaultLayout: 'split', comicDefaultMode: mode };
  const first = await reader(1, 1, true);
  let stop: Partial<CloudBook>;
  try {
    expect(first.host.textContent).not.toContain('1 / 1 · 100%');
    await first.load(first.image(1), 300);
    expect(first.host.querySelector('[data-comic-split]')?.getAttribute('data-comic-split'))
      .toBe(mode === 'ltr' ? 'left' : 'right');
    expect(first.save.mock.calls.at(-1)?.[1]).toMatchObject({
      lastReadPosition: 'cbz:1:1:1:0', readingPercentage: 0.5,
    });
    expect(shelfStatus({ ...first.book, ...first.save.mock.calls.at(-1)?.[1] })).toBe('在读');
    await act(async () => first.host.querySelector<HTMLButtonElement>('[title="下一页"]')!.click());
    stop = first.save.mock.calls.at(-1)![1];
    expect(stop).toMatchObject({ lastReadPosition: 'cbz:1:1:1:500000', readingPercentage: 1 });
    expect(shelfStatus({ ...first.book, ...stop })).toBe('已读完');
  } finally { await first.close(); }
  localStorage.clear();
  const next = await reader(1, 1, false, stop!);
  try {
    await next.load(next.image(1), 300);
    expect(next.host.querySelector('[data-comic-split]')?.getAttribute('data-comic-split'))
      .toBe(mode === 'ltr' ? 'right' : 'left');
    expect(next.host.textContent).toContain('后半页');
    await act(async () => next.host.querySelector<HTMLButtonElement>('[title="上一页"]')!.click());
    expect(next.save.mock.calls.at(-1)?.[1]).toMatchObject({
      lastReadPosition: 'cbz:1:1:1:0', readingPercentage: 0.5,
    });
  } finally { await next.close(); }
});

it('keeps the top anchor of the last strip and only finishes when the bottom is visible', async () => {
  defaults = { comicDefaultMode: 'strip' };
  const { host, image, load, save, book, close } = await reader(2, 2);
  try {
    const viewport = host.querySelector<HTMLElement>('[data-testid="comic-viewport"]')!;
    const tile = host.querySelector<HTMLElement>('[data-comic-page="2"]')!;
    Object.defineProperty(viewport, 'clientHeight', { value: 400 });
    Object.defineProperties(tile, { offsetTop: { value: 200 }, offsetHeight: { value: 2000 } });
    await load(image(2));
    await act(async () => { window.dispatchEvent(new Event('anx:inspect-progress')); });
    expect(save.mock.calls.at(-1)?.[1]).toMatchObject({ lastReadPosition: 'cbz:1:2:2:0', readingPercentage: 0.5 });
    const move = async (position: number) => {
      await act(async () => {
        viewport.scrollTop = position;
        viewport.dispatchEvent(new Event('scroll'));
      });
      await act(async () => { window.dispatchEvent(new Event('anx:inspect-progress')); });
      return save.mock.calls.at(-1)![1];
    };
    const middle = await move(1200);
    expect(middle).toMatchObject({ lastReadPosition: 'cbz:1:2:2:500000', readingPercentage: 0.75 });
    expect(shelfStatus({ ...book, ...middle })).toBe('在读');
    const end = await move(1800);
    expect(end).toMatchObject({ lastReadPosition: 'cbz:1:2:2:800000', readingPercentage: 1 });
    expect(shelfStatus({ ...book, ...end })).toBe('已读完');
    expect(host.textContent).toContain('2 / 2 · 100%');
    const rewind = await move(1000);
    expect(shelfStatus({ ...book, ...rewind })).toBe('在读');
  } finally { await close(); }
});

it('stores only display preferences for the exact edition, without cloning defaults or temporary zoom', async () => {
  localStorage.setItem(libraryStorageKey('comic.comic.edition'), JSON.stringify({ fit: 'height', light: true }));
  const key = libraryStorageKey('comic-display.comic.edition');
  const first = await reader(1);
  try {
    await act(async () => first.host.querySelector<HTMLButtonElement>('[title="漫画阅读设置"]')!.click());
    const select = first.host.querySelector<HTMLSelectElement>('select:not([aria-label="漫画自动翻页间隔"])')!;
    expect(select.value).toBe('contain');
    await act(async () => {
      select.value = 'width';
      select.dispatchEvent(new Event('change', { bubbles: true }));
    });
    const light = [...first.host.querySelectorAll('label')].find((label) => label.textContent?.includes('浅色背景'))!;
    await act(async () => light.querySelector('input')!.click());
    expect(JSON.parse(cloudState.getItem(key)!)).toEqual({ fit: 'width', light: true });
    expect(savePreference).not.toHaveBeenCalled();
    await act(async () => first.host.querySelector<HTMLButtonElement>('[title="关闭"]')!.click());
    await act(async () => first.host.querySelector<HTMLButtonElement>('[title="缩放"]')!.click());
    await act(async () => first.host.querySelector<HTMLButtonElement>('[title="放大"]')!.click());
    expect(JSON.parse(cloudState.getItem(key)!)).toEqual({ fit: 'width', light: true });
  } finally { await first.close(); }
  defaults = { comicDefaultLayout: 'split' };
  localStorage.clear();
  const fresh = await reader(1);
  try {
    await fresh.load(fresh.image(1), 300);
    expect(fresh.host.textContent).toContain('前半页');
    await act(async () => fresh.host.querySelector<HTMLButtonElement>('[title="漫画阅读设置"]')!.click());
    expect(fresh.host.querySelector<HTMLSelectElement>('select:not([aria-label="漫画自动翻页间隔"])')!.value).toBe('width');
    act(() => {
      cloudState.setItem(key, JSON.stringify({ fit: 'height' }));
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
    });
    expect(fresh.host.querySelector<HTMLSelectElement>('select:not([aria-label="漫画自动翻页间隔"])')!.value).toBe('height');
    await act(async () => {
      [...fresh.host.querySelectorAll('button')].find((b) => b.textContent === '恢复书库默认设置')!.click();
    });
    expect(cloudState.getItem(key)).toBeNull();
    expect(savePreference).toHaveBeenCalledWith(null);
  } finally { await fresh.close(); }
});

it('keeps the previous page visible until the requested page is displayed', async () => {
  defaults = { comicDefaultLayout: 'single' };
  const { host, image, load, close } = await reader(1, 4);
  try {
    const original = image(1);
    await load(original);
    await act(async () => host.querySelector<HTMLButtonElement>('[title="下一页"]')!.click());
    expect(host.querySelector('[data-comic-held] img')).toBe(original);
    const stage = host.querySelector('[data-testid="comic-viewport"] > div:last-of-type') as HTMLElement;
    expect(stage.querySelector('img')?.style.visibility).toBe('hidden');
    expect(host.querySelector('[aria-hidden] [alt="第 1 页"]')).not.toBeNull();
    await load(image(2));
    expect(stage.querySelector('img')?.style.visibility).toBe('visible');
    expect(host.querySelector('[aria-hidden] [alt="第 1 页"]')).toBeNull();
  } finally { await close(); }
});

it('keeps the whole old spread until both pages in the next spread load', async () => {
  defaults = { comicDefaultLayout: 'pair' };
  const { host, image, load, close } = await reader(3, 7);
  try {
    await load(image(2, true));
    await load(image(3));
    await load(image(2));
    await act(async () => host.querySelector<HTMLButtonElement>('[title="下一页"]')!.click());
    const stage = host.querySelector('[data-testid="comic-viewport"] > div:last-of-type') as HTMLElement;
    await load(image(4));
    expect(stage.querySelector('img')?.style.visibility).toBe('hidden');
    expect(host.querySelector('[aria-hidden] [alt="第 2 页"]')).not.toBeNull();
    await load(image(5, true));
    await load(image(5));
    expect(stage.querySelector('img')?.style.visibility).toBe('visible');
  } finally { await close(); }
});

it.each(['ltr', 'rtl'])('starts timed page turns only when requested and waits for each displayed page in %s mode', async (mode) => {
  defaults = { comicDefaultLayout: 'single', comicDefaultMode: mode, comicAutoFlipSeconds: 5 };
  vi.useFakeTimers();
  const { host, image, load, close } = await reader(1, 3);
  try {
    await load(image(1));
    const toggle = host.querySelector<HTMLButtonElement>('[title="开始自动翻页"]')!;
    expect(toggle.disabled).toBe(false);
    await act(async () => { toggle.click(); });
    await act(async () => { vi.advanceTimersByTime(4999); });
    expect(host.querySelector('[data-comic-page="1"]')).not.toBeNull();
    await act(async () => { vi.advanceTimersByTime(1); });
    expect(host.querySelector('[data-comic-page="2"]')).not.toBeNull();
    await act(async () => { vi.advanceTimersByTime(10000); });
    expect(host.querySelector('[data-comic-page="2"]')).not.toBeNull();
    await load(image(2));
    await act(async () => { vi.advanceTimersByTime(5000); });
    expect(host.querySelector('[data-comic-page="3"]')).not.toBeNull();
    await load(image(3));
    expect(toggle.getAttribute('aria-pressed')).toBe('false');
    await act(async () => { vi.advanceTimersByTime(15000); });
    expect(host.querySelector('[data-comic-page="3"]')).not.toBeNull();
  } finally { await close(); }
});

it('pauses the timer during zoom and scrubbing, then grants a full new interval', async () => {
  defaults = { comicDefaultLayout: 'single', comicAutoFlipSeconds: 5 };
  vi.useFakeTimers();
  const { host, image, load, close } = await reader(1, 4);
  const control = (label: string) => host.querySelector<HTMLButtonElement>('[title="' + label + '"]')!;
  const tick = (ms: number) => act(async () => { vi.advanceTimersByTime(ms); });
  const scrub = (type: string) => act(async () => {
    host.querySelector('input[type="range"]')!.dispatchEvent(new MouseEvent(type, { bubbles: true, button: 0 }));
  });
  try {
    await load(image(1));
    await act(async () => control('开始自动翻页').click());
    await tick(4500);
    await act(async () => control('缩放').click());
    await act(async () => control('放大').click());
    await act(async () => control('关闭缩放').click());
    await tick(15000);
    expect(image(1)).toBeTruthy();
    await act(async () => control('缩放').click());
    await act(async () => control('缩小').click());
    await act(async () => control('关闭缩放').click());
    await tick(4000);
    await scrub('pointerdown');
    await tick(8000);
    expect(image(1)).toBeTruthy();
    await scrub('pointercancel');
    await tick(4999);
    expect(image(1)).toBeTruthy();
    await tick(1);
    expect(image(2)).toBeTruthy();
  } finally { await close(); }
});

it('stores a user selected timer interval and validates custom values', () => {
  expect(comicPrefs({ comicAutoFlipSeconds: 15 }).comicAutoFlipSeconds).toBe(15);
  expect(comicPrefs({ comicAutoFlipSeconds: 2 }).comicAutoFlipSeconds).toBe(0);
  expect(comicPrefs({ comicAutoFlipSeconds: 120 }).comicAutoFlipSeconds).toBe(120);
});

it('saves the chosen timer interval to the current edition preferences', async () => {
  const { host, close } = await reader(1, 3);
  try {
    await act(async () => host.querySelector<HTMLButtonElement>('[title="漫画阅读设置"]')!.click());
    const timer = host.querySelector<HTMLSelectElement>('[aria-label="漫画自动翻页间隔"]')!;
    await act(async () => {
      timer.value = '15';
      timer.dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(savePreference).toHaveBeenCalledWith({ comicAutoFlipSeconds: 15 });
  } finally { await close(); }
});

it('accepts a remote fractional position without writing back a normalized whole page', async () => {
  defaults = { comicDefaultLayout: 'single' };
  const { host, image, load, save, close } = await reader(2, 4);
  try {
    await load(image(2));
    await act(async () => {
      window.dispatchEvent(new CustomEvent('anx:resolved-progress', {
        detail: { bookKey: 'comic', lastReadPosition: 'cbz:1:4:4:220000', readingPercentage: 0.9 },
      }));
    });
    await load(image(4));
    await act(async () => { window.dispatchEvent(new Event('anx:inspect-progress')); });
    expect(save).not.toHaveBeenCalled();
    expect(host.textContent).toContain('4 / 4 · 90%');
    await act(async () => host.querySelector<HTMLButtonElement>('[title="上一页"]')!.click());
    await load(image(3));
    expect(save.mock.calls.at(-1)?.[1]).toMatchObject({
      lastReadPosition: 'cbz:1:3:4:0', readingPercentage: 0.75,
    });
  } finally { await close(); }
});

it('reopening a remote strip bookmark in paged mode does not erase its offset or mark the book complete', async () => {
  defaults = { comicDefaultLayout: 'single' };
  const { host, image, load, save, close } = await reader(4, 4, false, {
    lastReadPosition: 'cbz:1:4:4:220000', readingPercentage: 0.9,
  });
  try {
    await load(image(4));
    await act(async () => { window.dispatchEvent(new Event('anx:inspect-progress')); });
    expect(save).not.toHaveBeenCalled();
    expect(host.textContent).toContain('4 / 4 · 90%');
  } finally { await close(); }
});

it.each(['ltr', 'rtl'])('rotates the selected physical side, keeps edition scope and pauses timed turns (%s)', async (mode) => {
  defaults = { comicDefaultLayout: 'pair', comicDefaultMode: mode, comicAutoFlipSeconds: 5 };
  vi.useFakeTimers();
  const first = await reader(2, 7);
  const { host, image, load } = first;
  const click = (name: string) => act(async () => {
    const button = [...host.querySelectorAll('button')].find((b) => b.title === name || b.textContent === name);
    expect(button?.disabled, name).toBe(false);
    button!.click();
  });
  const key = libraryStorageKey('comic-display.comic.edition');
  try {
    await load(image(2));
    await load(image(3, true));
    await load(image(3));
    await click('开始自动翻页');
    await click('旋转漫画');
    await click((mode === 'rtl' ? '左页' : '右页') + ' · 第 3 页');
    await click('顺时针旋转 90°');
    expect(JSON.parse(cloudState.getItem(key)!)).toEqual({ rotation: { all: 0, pages: { '3': 1 } } });
    expect(image(2)).toBeNull();
    expect(image(3).style.transform).toContain('90deg');
    await act(async () => { vi.advanceTimersByTime(10000); });
    expect(image(3)).toBeTruthy();
    await click('恢复原图方向');
    expect(image(3).style.transform).toBe('');
    expect(image(2)).toBeTruthy();
    await load(image(2));
    await click('顺时针旋转 90°');
    vi.stubGlobal('confirm', vi.fn(() => false));
    await click('应用到全书（90°）');
    expect(JSON.parse(cloudState.getItem(key)!).rotation.all).toBe(0);
    vi.stubGlobal('confirm', vi.fn(() => true));
    await click('应用到全书（90°）');
    await click('恢复原图方向');
    expect(JSON.parse(cloudState.getItem(key)!).rotation).toEqual({ all: 1, pages: { '3': 0 } });
    await click('关闭');
    await act(async () => { vi.advanceTimersByTime(4999); });
    expect(image(3)).toBeTruthy();
    await act(async () => { vi.advanceTimersByTime(1); });
    expect(image(4)).toBeTruthy();
  } finally { await first.close(); }
  for (const [other, rotated] of [[{}, true], [{ bookKey: 'other' }, false], [{ fileSha256: 'new' }, false]] as const) {
    const view = await reader(2, 7, false, other);
    try {
      await view.load(view.image(2));
      expect(view.image(2).style.transform.includes('90deg')).toBe(rotated);
    } finally { await view.close(); }
  }
});

it('applies rotated asymmetric margins to each new edge and retains the original scan', async () => {
  const { rotateScan } = await import('../reader/comicImage');
  const raw = { width: 120, height: 240, left: 3, right: 4, top: 5, bottom: 6 };
  expect(rotateScan(raw, 1)).toEqual({ width: 240, height: 120, left: 6, right: 5, top: 3, bottom: 4 });
  expect(rotateScan(raw, 3)).toEqual({ width: 240, height: 120, left: 5, right: 6, top: 4, bottom: 3 });
  expect(rotateScan(raw, 4)).toEqual(raw);
});

it('changes a strip tile height without changing the anchored original page', async () => {
  defaults = { comicDefaultMode: 'strip' };
  const { host, load, image, close } = await reader(3, 5);
  try {
    const tile = host.querySelector<HTMLElement>('[data-comic-page="3"]')!;
    await load(image(3));
    expect(tile.style.height).toBe('400px');
    await act(async () => host.querySelector<HTMLButtonElement>('[title="旋转漫画"]')!.click());
    await act(async () => [...host.querySelectorAll('button')].find(b => b.textContent === '顺时针旋转 90°')!.click());
    expect(tile.style.height).toBe('225px');
    expect(tile.querySelector('img')?.style.transform).toContain('90deg');
    await act(async () => host.querySelector<HTMLButtonElement>('[title="关闭"]')!.click());
    expect(host.querySelector<HTMLInputElement>('[aria-label="漫画页码进度条"]')?.value).toBe('3');
  } finally { await close(); }
});

it('targets the main visible strip scan, keeps the explicit selection across scroll, and keeps the visible midpoint in place', async () => {
  defaults = { comicDefaultMode: 'strip' };
  const { host, load, image, close } = await reader(2, 8);
  try {
    const viewport = host.querySelector<HTMLElement>('[data-testid="comic-viewport"]')!;
    const click = async (label: string) => {
      const match = [...host.querySelectorAll('button')].find(
        b => b.title === label || b.getAttribute('aria-label') === label || b.textContent === label,
      );
      expect(match?.disabled, label).toBe(false);
      await act(async () => match!.click());
    };
    for (const n of [2, 3, 4, 5]) {
      await load(image(n));
      const tile = host.querySelector<HTMLElement>(`[data-comic-page="${n}"]`)!;
      Object.defineProperties(tile, {
        offsetHeight: { get: () => parseInt(tile.style.height) },
        offsetTop: { get: () => (n - 2) * 400 },
      });
    }
    viewport.scrollTop = 320;
    await click('旋转漫画');
    expect(host.querySelector('header [title="旋转漫画"]')).toBeTruthy();
    expect(host.querySelector('header [title="放大镜"]')).toBeTruthy();
    expect(host.querySelector('[aria-pressed="true"][aria-label="选择第 3 页原图"]')).toBeTruthy();
    await click('选择第 4 页原图');
    await act(async () => {
      viewport.scrollTop = 560;
      viewport.dispatchEvent(new Event('scroll'));
    });
    expect(host.querySelector('[aria-pressed="true"][aria-label="选择第 4 页原图"]')).toBeTruthy();
    await click('顺时针旋转 90°');
    expect(image(3).style.transform).toBe('');
    expect(image(4).style.transform).toContain('90deg');
    expect(JSON.parse(cloudState.getItem(libraryStorageKey('comic-display.comic.edition'))!).rotation)
      .toEqual({ all: 0, pages: { '4': 1 } });
    expect(host.querySelector('aside [role="status"]')?.textContent).toContain('第 4 页');
    expect(viewport.scrollTop).toBeCloseTo(481.25);
  } finally { await close(); }
});

it('keeps the lens active across manual turns and pauses automatic turns until dismissal', async () => {
  defaults = { comicDefaultLayout: 'single', comicAutoFlipSeconds: 5 };
  vi.useFakeTimers();
  const { host, image, load, close } = await reader(1, 4);
  const click = (label: string) => act(async () => {
    [...host.querySelectorAll('button')].find(b => b.title === label || b.textContent === label)!.click();
  });
  const tick = (ms: number) => act(async () => { vi.advanceTimersByTime(ms); });
  try {
    expect([...host.querySelectorAll('header [role="group"] button')].map(b => b.getAttribute('aria-label')))
      .toEqual(['缩放', '旋转', '放大镜', '页面缩略图', '漫画阅读设置']);
    expect(host.querySelector('[title="漫画翻译"],[title="高清原图"]')).toBeNull();
    expect(host.querySelector('img[src*="variant=original"]')).toBeNull();
    await load(image(1));
    await click('开始自动翻页');
    await tick(4500);
    await click('放大镜');
    await click('3×');
    await tick(15000);
    expect(image(1)).toBeTruthy();
    await click('下一页');
    expect(host.querySelector('[data-comic-lens]')).toBeNull();
    await load(image(2));
    expect(host.querySelector('[data-comic-lens="2"] img')?.getAttribute('src')).toMatch(/page\/1.*variant=original.*v=edition/);
    await click('查看整张原图');
    await tick(15000);
    expect(host.querySelector('[data-comic-original="2"]')).toBeTruthy();
    await click('返回放大镜');
    expect(host.querySelector('[aria-label="放大倍率"] [aria-pressed=true]')?.textContent).toBe('3×');
    await click('关闭放大镜');
    await tick(4999);
    expect(image(2)).toBeTruthy();
    await tick(1);
    expect(image(3)).toBeTruthy();
  } finally { await close(); }
});
