import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, outbox } from '../api/client';
import type { CloudBook } from '../api/types';
import { comicPrefs } from '../reader/ComicSettings';
import { ComicReaderView } from '../reader/ComicReaderView';
import { shelfPercent, shelfStatus } from '../utils/shelf';

vi.mock('../reader/useBookPreferences', () => ({
  useBookPreferences: () => ({ ready: true }),
}));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ ready: true, values: { comicDefaultLayout: 'pair' } }),
}));

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});

async function reader(page: number, total = 5, unread = false) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('ResizeObserver', class {
    observe() {}
    disconnect() {}
  });
  const save = vi.spyOn(api, 'updateProgress').mockResolvedValue(undefined);
  const book = {
    bookKey: 'comic',
    format: 'cbz',
    fileSha256: 'edition',
    lastReadPosition: unread ? '' : `cbz:1:${page}:${total}:0`,
    readingPercentage: unread ? 0 : page / total,
  } as CloudBook;
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  client.setQueryData(['comicManifest', book.bookKey, book.fileSha256], { pageCount: total });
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
    expect(saved).toMatchObject({ lastReadPosition: 'cbz:1:5:5:0', readingPercentage: 1 });
    expect(shelfStatus({ ...book, ...saved })).toBe('已读完');
    expect(shelfPercent({ ...book, ...saved })).toBe(100);
    expect(host.textContent).toContain('4–5 / 5 · 100%');
    await act(async () => { host.querySelector<HTMLButtonElement>('[title="上一页"]')!.click(); });
    await load(image(3));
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
      'comic', { lastReadPosition: 'cbz:1:1:5:0', readingPercentage: 0.2 }, { first: true, accepts: expect.any(Function) },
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
