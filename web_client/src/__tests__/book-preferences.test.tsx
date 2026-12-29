import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { endCloudVisit } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';
import { useBookPreferences } from '../reader/useBookPreferences';

let root: ReturnType<typeof createRoot>, client: QueryClient;
let current: ReturnType<typeof useBookPreferences>;
const fetcher = vi.fn<typeof fetch>();
const ok = (revision: string, values: Record<string, unknown> | null = null) =>
  Response.json({ verified: true, revision, values });
const wait = async (test: () => boolean) => {
  for (let i = 0; i < 50 && !test(); i++)
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 5)); });
  expect(test()).toBe(true);
};
function Reader({ sha }: { sha: string }) {
  current = useBookPreferences({ bookKey: 'md5:sample', fileSha256: sha } as CloudBook);
  return null;
}
async function render(sha = 'one') {
  await act(async () => root.render(
    <QueryClientProvider client={client}><Reader key={sha} sha={sha} /></QueryClientProvider>,
  ));
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', fetcher);
  root = createRoot(document.createElement('div'));
  client = new QueryClient();
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  fetcher.mockReset();
  vi.unstubAllGlobals();
});

it('serializes sparse per-book edits and reset using each preceding server receipt', async () => {
  fetcher.mockResolvedValueOnce(ok('r1', { width: 75 }));
  await render();
  await wait(() => current.ready);
  let reply!: (response: Response) => void;
  fetcher.mockImplementationOnce(() => new Promise((resolve) => { reply = resolve; }))
    .mockResolvedValueOnce(ok('r3', { width: 60, mode: 'rtl' }))
    .mockResolvedValueOnce(ok('r4'));
  let a!: Promise<boolean>, b!: Promise<boolean>;
  await act(async () => {
    a = current.save({ width: 60 });
    b = current.save({ mode: 'rtl' });
  });
  await wait(() => current.values?.mode === 'rtl');
  expect(current.values).toEqual({ width: 60, mode: 'rtl' });
  expect(fetcher).toHaveBeenCalledTimes(2);
  await act(async () => {
    reply(ok('r2', { width: 60 }));
    expect(await Promise.all([a, b])).toEqual([true, true]);
  });
  await wait(() => !current.saving);
  await act(async () => { expect(await current.save(null)).toBe(true); });
  await wait(() => !current.saving && current.values === null);
  expect(fetcher.mock.calls.slice(1).map(([url, opts]) => {
    expect(url).toBe('/api/books/md5%3Asample/preferences?sha=one');
    return JSON.parse(String(opts?.body));
  })).toEqual([
    { revision: 'r1', patch: { width: 60 } },
    { revision: 'r2', patch: { mode: 'rtl' } },
    { revision: 'r3', patch: null },
  ]);
});

it('never saves before a fresh edition check, on conflict or after an unverified response', async () => {
  let reply!: (response: Response) => void;
  fetcher.mockImplementationOnce(() => new Promise((resolve) => { reply = resolve; }))
    .mockResolvedValueOnce(Response.json({ verified: false }));
  await render();
  expect(await current.save({ width: 75 })).toBe(false);
  await act(async () => { reply(Response.json({ verified: true, conflict: true })); });
  await wait(() => current.ready);
  expect(current.conflicts).toEqual(['md5:sample']);
  expect(current.unverified).toBe(false);
  expect(await current.save(null)).toBe(false);
  await render('replacement');
  await wait(() => current.ready);
  expect(current.unverified).toBe(true);
  expect(await current.save({ width: 75 })).toBe(false);
  expect(fetcher).toHaveBeenCalledTimes(2);
});

it('rejects a stale change, drops optimistic values and rechecks the server without a retry', async () => {
  fetcher.mockResolvedValueOnce(ok('r1', { mode: 'ltr' }))
    .mockResolvedValueOnce(Response.json({ error: 'preference_conflict' }, { status: 409 }))
    .mockResolvedValueOnce(ok('r2', { mode: 'strip' }));
  await render();
  await wait(() => current.ready);
  await act(async () => {
    const earlier = current.save({ mode: 'rtl' });
    const queued = current.save({ width: 90 });
    expect(await Promise.all([earlier, queued])).toEqual([false, false]);
  });
  await wait(() => current.values?.mode === 'strip' && !current.saving);
  expect(fetcher.mock.calls.filter(([, init]) => init?.method === 'PATCH')).toHaveLength(1);
});

it('does not send a queued edit or apply an in-flight receipt to a subsequent visit', async () => {
  let reply!: (response: Response) => void;
  fetcher.mockResolvedValueOnce(ok('r1'))
    .mockImplementationOnce(() => new Promise((resolve) => { reply = resolve; }));
  await render();
  await wait(() => current.ready);
  let a!: Promise<boolean>, b!: Promise<boolean>;
  await act(async () => {
    a = current.save({ width: 70 });
    b = current.save({ width: 80 });
  });
  await wait(() => current.saving);
  await act(async () => {
    root.unmount();
    endCloudVisit();
    reply(ok('r2', { width: 70 }));
    expect(await Promise.all([a, b])).toEqual([false, false]);
  });
  expect(fetcher).toHaveBeenCalledTimes(2);
});
