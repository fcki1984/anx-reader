import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { it, expect, vi } from 'vitest';
import { useReaderBack } from '../reader/useReaderBack';
import { emptySearch, scanPdf } from '../reader/pdfSearch';

it('Back, Escape and manual dismiss each close one layer and preserve the reader route', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('div');
  const root = createRoot(target);
  const route = { key: 'reader', idx: 4, usr: { test: true } };
  const path = '/read/sample?cfi=chapter';
  history.replaceState(route, '', path);
  function Reader() {
    const [depth, set] = useState(2);
    useReaderBack(depth === 2 && (() => set(1)), depth > 0 && (() => set(0)));
    return <button onClick={() => set(depth ? 0 : 1)}>{depth}</button>;
  }
  const pop = () =>
    new Promise<void>((resolve) => window.addEventListener('popstate', () => resolve(), { once: true }));
  try {
    await act(async () => root.render(<Reader />));
    expect(history.state).toMatchObject({ ...route, anxReaderLayer: true });
    await act(async () => {
      const done = pop();
      history.back();
      await done;
    });
    expect(target.textContent).toBe('1');
    expect(history.state).toMatchObject({ ...route, anxReaderLayer: true });
    let done = pop();
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    });
    await act(async () => done);
    expect(target.textContent).toBe('0');
    expect(history.state).toEqual(route);
    await act(async () => target.querySelector('button')!.click());
    done = pop();
    await act(async () => target.querySelector('button')!.click());
    await act(async () => done);
    expect(history.state).toEqual(route);
    expect(location.pathname + location.search).toBe(path);
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});

it('tracks failed PDF pages, retries only outstanding pages and keeps original hit order', async () => {
  let state = emptySearch;
  const report = (next: typeof state) => {
    state = next;
  };
  const failing = new Set([1, 2, 4]);
  const read = vi.fn(async (page: number) => {
    if (failing.has(page)) throw Error('range unavailable');
    return page === 2 ? '' : 'Match MATCH';
  });
  const run = (retry = false) => scanPdf('match', 5, read, () => true, report, retry ? state : undefined);
  await run();
  expect(state).toMatchObject({ failed: [1, 2, 4], attempted: 5 });
  expect(state.hits.map((hit) => hit.pageNumber)).toEqual([3, 3, 5, 5]);
  read.mockClear();
  failing.delete(4);
  await run(true);
  expect(read.mock.calls.flat()).toEqual([1, 2, 4]);
  expect(state.failed).toEqual([1, 2]);
  read.mockClear();
  failing.clear();
  await run(true);
  expect(read.mock.calls.flat()).toEqual([1, 2]);
  expect(state.failed).toEqual([]);
  expect(state.hits.map((hit) => hit.pageNumber)).toEqual([1, 1, 3, 3, 4, 4, 5, 5]);
});

it('distinguishes an unread page from no match, scans past 200 hits and ignores cancelled reads', async () => {
  let state = emptySearch;
  const report = (next: typeof state) => {
    state = next;
  };
  await scanPdf(
    'X',
    5,
    async (n) => {
      if (n === 1) throw Error();
      return n === 2 ? 'x'.repeat(250) : n === 5 ? '尾页 X' : '';
    },
    () => true,
    report,
  );
  expect(state.hits).toHaveLength(251);
  expect(state.hits[249]).toMatchObject({ pageNumber: 2, matchIndex: 249 });
  expect(state.hits.at(-1)).toMatchObject({ pageNumber: 5, matchIndex: 3 });
  expect(state.attempted).toBe(5);
  expect(state.failed).toEqual([1]);
  await scanPdf(
    'X',
    5,
    async () => 'x',
    () => true,
    report,
    state,
  );
  expect(state.hits).toHaveLength(252);
  expect(state.hits[0].pageNumber).toBe(1);
  expect(state.failed).toEqual([]);
  let active = true;
  await scanPdf(
    'X',
    1,
    async () => {
      active = false;
      return '';
    },
    () => active,
    report,
  );
  expect(state.hits).toHaveLength(252);
  await scanPdf(
    'X',
    1,
    async () => {
      throw Error();
    },
    () => true,
    report,
  );
  expect(state).toEqual({ attempted: 1, failed: [1], hits: [] });
  await scanPdf(
    'X',
    1,
    async () => '',
    () => true,
    report,
    state,
  );
  expect(state).toEqual({ attempted: 1, failed: [], hits: [] });
});

it('keeps literal PDF hit and excerpt offsets in the original UTF-16 text', async () => {
  const page = 'İ 🏮 One [word]? then ' + 'x'.repeat(40) + ' two [WORD]?';
  await scanPdf('[word]?', 1, async () => page, () => true, ({ hits }) => {
    expect(hits.map((hit) => hit.matchIndex)).toEqual([page.indexOf('[word]?'), page.indexOf('[WORD]?')]);
    for (const hit of hits) {
      expect(hit.snippet.slice(hit.snippetOffset, hit.snippetOffset + 7)).toBe(
        page.slice(hit.matchIndex, hit.matchIndex + 7),
      );
    }
  });
});
