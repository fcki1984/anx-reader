import { act, useLayoutEffect } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, authChangeKey, currentDeviceId, sessionCheckEvent } from '../api/client';
import { readIdentity, useWebIdentity } from '../api/useWebIdentity';
import { clearReaderResources } from '../reader/readerResources';
import { clearShelfImports } from '../api/shelfImports';

vi.mock('../reader/readerResources', () => ({ clearReaderResources: vi.fn() }));
vi.mock('../api/shelfImports', () => ({ clearShelfImports: vi.fn() }));

const person = (deviceId: string) => ({
  deviceId, deviceName: 'browser', generation: 'g', libraryId: 'shelf', latestSeq: 1, platform: 'web',
});
const unauthorized = () => Response.json({ error: 'unauthorized' }, { status: 401 });
const network = () => { throw new TypeError('ERR_HTTP2_PROTOCOL_ERROR'); };
beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  vi.clearAllMocks();
  localStorage.clear();
});
const advance = (n = 10) => act(async () => { await vi.advanceTimersByTimeAsync(n); });

async function gate() {
  const calls: string[] = [];
  vi.mocked(clearReaderResources).mockImplementation(() => { calls.push('clear'); });
  const host = document.createElement('div');
  const qc = new QueryClient();
  const root = createRoot(host);
  let check!: ReturnType<typeof useWebIdentity>;
  function Reader({ id }: { id: string }) {
    useLayoutEffect(() => {
      calls.push('mount ' + id);
      return () => { calls.push('unmount ' + id); };
    }, [id]);
    return <span>{id}</span>;
  }
  function Probe() {
    check = useWebIdentity();
    const { loading, changed, me } = check;
    if (changed) return 'library';
    if (loading) return 'loading';
    if (me === null) return 'password';
    return me ? <Reader id={me.deviceId} /> : 'network';
  }
  await act(async () => root.render(<QueryClientProvider client={qc}><Probe /></QueryClientProvider>));
  await advance();
  return {
    calls, qc, text: () => host.textContent,
    retry: async () => { await act(async () => check.retry()); await advance(); },
    close: async () => { await act(async () => root.unmount()); qc.clear(); },
  };
}

it('keeps network errors distinct from revocation and retries only identity GETs', async () => {
  const get = vi.fn().mockImplementationOnce(network)
    .mockResolvedValueOnce(new Response('<html/>', { status: 401 }))
    .mockResolvedValueOnce(Response.json({ error: 'bad_gateway' }, { status: 503 }))
    .mockResolvedValueOnce(Response.json(person('device')))
    .mockResolvedValueOnce(unauthorized());
  vi.stubGlobal('fetch', get);
  const scope = await gate();
  try {
    expect(scope.text()).toBe('loading');
    await advance(1500);
    expect(scope.text()).toBe('network');
    expect(get).toHaveBeenCalledTimes(3);
    await scope.retry();
    expect(scope.text()).toBe('device');
    await scope.retry();
    expect(scope.text()).toBe('password');
    expect(get).toHaveBeenCalledTimes(5);
    for (const [url, init] of get.mock.calls) {
      expect(url).toBe('/api/auth/me');
      expect(init.method).toBe('GET');
    }
  } finally { await scope.close(); }
});

it('does not throw away a mounted reader on transient failure, clears it before switching devices', async () => {
  const get = vi.spyOn(api, 'me').mockResolvedValueOnce(person('A')).mockImplementation(network);
  const scope = await gate();
  try {
    expect(scope.text()).toBe('A');
    scope.qc.setQueryData(['book', 'one'], 'old');
    await scope.retry();
    await advance(1500);
    expect(scope.text()).toBe('A');
    expect(clearReaderResources).not.toHaveBeenCalled();
    get.mockResolvedValue(person('B'));
    await scope.retry();
    expect(scope.text()).toBe('B');
    expect(scope.calls).toEqual(['mount A', 'unmount A', 'clear', 'mount B']);
    expect(clearShelfImports).toHaveBeenCalledWith(scope.qc);
    expect(scope.qc.getQueryData(['book', 'one'])).toBeUndefined();
  } finally { await scope.close(); }
});

it.each(['session', 'storage'])('blocks the old session immediately on a %s change', async (kind) => {
  vi.spyOn(api, 'me').mockResolvedValueOnce(person('old')).mockImplementation(network);
  const scope = await gate();
  try {
    expect(scope.text()).toBe('old');
    await act(async () => {
      window.dispatchEvent(kind === 'session' ? new Event(sessionCheckEvent)
        : new StorageEvent('storage', { key: authChangeKey, newValue: 'changed' }));
    });
    await advance();
    expect(scope.text()).toBe('loading');
    await advance(1500);
    expect(scope.text()).toBe('network');
  } finally { await scope.close(); }
});

it('times out a hung check and ignores malformed or cancelled responses without changing identity', async () => {
  const initial = currentDeviceId();
  const f = vi.fn().mockResolvedValueOnce(Response.json({ libraryId: 'shelf', generation: 'g' }))
    .mockImplementationOnce((_, init) => new Promise((_, reject) => {
      init.signal.addEventListener('abort', () => reject(init.signal.reason));
    }));
  vi.stubGlobal('fetch', f);
  await expect(readIdentity(new AbortController().signal)).rejects.toMatchObject({ status: 502 });
  const hung = expect(readIdentity(new AbortController().signal)).rejects.toMatchObject({ name: 'AbortError' });
  await advance(10001);
  await hung;
  const controller = new AbortController();
  f.mockImplementationOnce(() => {
    controller.abort();
    return Promise.resolve(Response.json(person('late')));
  });
  await expect(readIdentity(controller.signal)).rejects.toMatchObject({ name: 'AbortError' });
  expect(currentDeviceId()).toBe(initial);
});

it('does not announce an incomplete login reply as a new verified device', async () => {
  const post = vi.fn().mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(person('B')));
  vi.stubGlobal('fetch', post);
  await expect(api.login('sample')).rejects.toMatchObject({ status: 502, code: 'invalid_session_response' });
  expect(localStorage.getItem(authChangeKey)).toBeNull();
  expect(post).toHaveBeenCalledTimes(1);
  await expect(api.login('sample')).resolves.toMatchObject({ deviceId: 'B' });
  expect(localStorage.getItem(authChangeKey)).toBeTruthy();
});

it('does not announce a logout or clear the current library on an unconfirmed response', async () => {
  const post = vi.fn()
    .mockResolvedValueOnce(Response.json(person('web')))
    .mockResolvedValueOnce(Response.json({}))
    .mockResolvedValueOnce(Response.json({ ok: true }));
  vi.stubGlobal('fetch', post);
  await api.me();
  await expect(api.logout()).rejects.toMatchObject({ code: 'invalid_session_response' });
  expect(currentDeviceId()).toBe('web');
  expect(localStorage.getItem(authChangeKey)).toBeNull();
  expect(post).toHaveBeenCalledTimes(2);
  await api.logout();
  expect(currentDeviceId()).toBeUndefined();
  expect(localStorage.getItem(authChangeKey)).toBeTruthy();
  expect(post).toHaveBeenCalledTimes(3);
});
