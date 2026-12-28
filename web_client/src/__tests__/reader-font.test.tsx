import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { useReaderFont } from '../reader/useReaderFont';

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const deferred = <T,>() => {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
};

function setup() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('FontFace', class { load() { return Promise.resolve(this); } });
  let current: ReturnType<typeof useReaderFont> | undefined;
  let props: { name: string; url: string; loading: boolean } = { name: 'system', url: '', loading: false };
  const reload = vi.fn();
  const target = document.createElement('div');
  const root = createRoot(target);
  function Host() {
    current = useReaderFont(
      props.name,
      props.name === 'system' ? '' : props.name,
      props.name === 'system' ? [] : [{ name: props.name, url: props.url }],
      props.loading,
      reload,
    );
    return null;
  }
  const render = (name: string, url: string, loading = false) => {
    props = { name, url, loading };
    act(() => root.render(<Host />));
  };
  return { root, render, get: () => current!, reload };
}

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('keeps the decoded font while a later choice is loading or fails, and retry applies it', async () => {
  const first = deferred<Response>();
  const second = deferred<Response>();
  const fetcher = vi.fn().mockReturnValueOnce(first.promise).mockReturnValueOnce(second.promise);
  vi.stubGlobal('fetch', fetcher);
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValueOnce('blob:first').mockReturnValueOnce('blob:second'), revokeObjectURL: vi.fn() });
  const view = setup();

  view.render('First.otf', '/font?sha=1');
  await act(async () => { first.resolve(new Response(new Blob(['font one']))); await tick(); });
  expect(view.get()).toMatchObject({ name: 'First.otf', url: 'blob:first', status: 'ready' });

  view.render('Second.otf', '/font?sha=2');
  expect(view.get()).toMatchObject({ name: 'First.otf', url: 'blob:first', status: 'loading' });
  await act(async () => { second.resolve(new Response('broken', { status: 500 })); await tick(); });
  expect(view.get()).toMatchObject({ name: 'First.otf', url: 'blob:first', status: 'error' });

  const retryResponse = new Response(new Blob(['font two']));
  fetcher.mockResolvedValueOnce(retryResponse);
  act(() => view.get().retry());
  await act(async () => { await tick(); });
  expect(view.reload).toHaveBeenCalledTimes(1);
  expect(view.get()).toMatchObject({ name: 'Second.otf', url: 'blob:second', status: 'ready' });
  await act(async () => view.root.unmount());
  expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:first');
  expect(URL.revokeObjectURL).toHaveBeenCalledWith('blob:second');
});

it('retains the old face while the same name is fetched at a new content version', async () => {
  const first = deferred<Response>();
  const update = deferred<Response>();
  const fetcher = vi.fn().mockReturnValueOnce(first.promise).mockReturnValueOnce(update.promise);
  vi.stubGlobal('fetch', fetcher);
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValueOnce('blob:v1').mockReturnValueOnce('blob:v2'), revokeObjectURL: vi.fn() });
  const view = setup();

  view.render('Same.otf', '/font?sha=v1');
  await act(async () => { first.resolve(new Response(new Blob(['one']))); await tick(); });
  view.render('Same.otf', '/font?sha=v2');
  expect(view.get()).toMatchObject({ name: 'Same.otf', url: 'blob:v1', status: 'loading' });
  await act(async () => { update.resolve(new Response(new Blob(['two']))); await tick(); });
  expect(view.get()).toMatchObject({ name: 'Same.otf', url: 'blob:v2', status: 'ready' });
  await act(async () => view.root.unmount());
});

it('uses the last completed selection when font responses finish out of order', async () => {
  const stale = deferred<Response>();
  const fetcher = vi.fn().mockReturnValueOnce(stale.promise).mockResolvedValueOnce(new Response(new Blob(['latest'])));
  vi.stubGlobal('fetch', fetcher);
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValue('blob:latest'), revokeObjectURL: vi.fn() });
  const view = setup();

  view.render('Earlier.otf', '/font?sha=earlier');
  await act(async () => { await tick(); }); // Let the earlier request start before changing selection.
  view.render('Latest.otf', '/font?sha=latest');
  await act(async () => { await tick(); await tick(); });
  expect(view.get()).toMatchObject({ name: 'Latest.otf', url: 'blob:latest', status: 'ready' });

  await act(async () => { stale.resolve(new Response(new Blob(['stale']))); await tick(); });
  expect(view.get()).toMatchObject({ name: 'Latest.otf', url: 'blob:latest', status: 'ready' });
  await act(async () => view.root.unmount());
});


it('releases the previous URL after a successful switch, while keeping the new one live', async () => {
  const first = deferred<Response>();
  const second = deferred<Response>();
  const revoke = vi.fn();
  const fetcher = vi.fn().mockReturnValueOnce(first.promise).mockReturnValueOnce(second.promise);
  vi.stubGlobal('fetch', fetcher);
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValueOnce('blob:old').mockReturnValueOnce('blob:new'), revokeObjectURL: revoke });
  const view = setup();

  view.render('Old.otf', '/font?sha=1');
  await act(async () => { first.resolve(new Response(new Blob(['one']))); await tick(); });
  view.render('New.otf', '/font?sha=2');
  await act(async () => { second.resolve(new Response(new Blob(['two']))); await tick(); });
  expect(view.get()).toMatchObject({ name: 'New.otf', url: 'blob:new', status: 'ready' });
  expect(revoke).not.toHaveBeenCalled();

  await new Promise((resolve) => setTimeout(resolve, 2100));
  expect(revoke).toHaveBeenCalledTimes(1);
  expect(revoke).toHaveBeenCalledWith('blob:old');

  view.render('system', '');
  expect(revoke).not.toHaveBeenCalledWith('blob:new');
  await new Promise((resolve) => setTimeout(resolve, 2100));
  expect(revoke).toHaveBeenCalledTimes(2);
  expect(revoke).toHaveBeenCalledWith('blob:new');
  await act(async () => view.root.unmount());
});

it('revokes a candidate whose bytes cannot be decoded', async () => {
  const revoke = vi.fn();
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(new Blob(['not a font']))));
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValue('blob:bad'), revokeObjectURL: revoke });
  const view = setup();
  vi.stubGlobal('FontFace', class { load() { return Promise.reject(new Error('decode failed')); } });

  view.render('Broken.otf', '/font?sha=bad');
  await act(async () => { await tick(); await tick(); });
  expect(view.get()).toMatchObject({ name: 'system', url: '', status: 'error' });
  expect(revoke).toHaveBeenCalledExactlyOnceWith('blob:bad');
  await act(async () => view.root.unmount());
  expect(revoke).toHaveBeenCalledExactlyOnceWith('blob:bad');
});

it('revokes a candidate when selection changes while decoding is pending', async () => {
  const decode = deferred<FontFace>();
  const revoke = vi.fn();
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(new Blob(['font']))));
  vi.stubGlobal('URL', { ...URL, createObjectURL: vi.fn().mockReturnValue('blob:cancelled'), revokeObjectURL: revoke });
  const view = setup();
  vi.stubGlobal('FontFace', class { load() { return decode.promise; } });

  view.render('Pending.otf', '/font?sha=pending');
  await act(async () => { await tick(); await tick(); });
  view.render('system', '');
  decode.resolve({} as FontFace);
  await act(async () => { await tick(); });
  expect(view.get()).toMatchObject({ name: 'system', url: '', status: 'ready' });
  expect(revoke).toHaveBeenCalledExactlyOnceWith('blob:cancelled');
  await act(async () => view.root.unmount());
});
