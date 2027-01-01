import { afterEach, expect, it, vi } from 'vitest';
import { api, sessionCheckEvent } from '../api/client';

afterEach(() => vi.unstubAllGlobals());

function sample(name: string, size: number) {
  const file = new File(['x'], name);
  Object.defineProperty(file, 'size', { value: size });
  Object.defineProperty(file, 'arrayBuffer', {
    value: () => {
      throw new Error('The entire file was copied into JavaScript');
    },
  });
  return file;
}

it('sends the original File and its size for new books, repair and assets', async () => {
  const fetcher = vi.fn(async (_url: string, _args: RequestInit) => Response.json({}));
  vi.stubGlobal('fetch', fetcher);
  const book = sample('原件.epub', 2 ** 31 + 1);
  const text = sample('卷一.TXT', (32 << 20) + 1);
  const font = sample('字体.ttf', 2 ** 31 + 1);
  await api.importBookFile(book);
  await api.importBookFile(text, undefined, 'md5:example');
  await api.uploadAsset('font', font);
  expect(fetcher.mock.calls[1][0]).toBe('/api/books/import?repairKey=md5%3Aexample');
  for (const [i, file] of [book, text, font].entries()) {
    const { headers, body } = fetcher.mock.calls[i][1];
    expect(body).toBe(file);
    expect(new Headers(headers).get('X-Anx-File-Size')).toBe(String(file.size));
    expect(new Headers(headers).get('X-Filename')).toBe(encodeURIComponent(file.name));
  }
});

it('rejects empty or invalid file sizes before making a request', async () => {
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  await expect(api.importBookFile(sample('empty.epub', 0))).rejects.toMatchObject({ status: 400 });
  await expect(api.importBookFile(sample('big.epub', Number.MAX_SAFE_INTEGER + 1))).rejects.toMatchObject({ status: 400 });
  await expect(api.importBookFile(sample('big.TXT', NaN))).rejects.toMatchObject({ status: 400 });
  await expect(api.uploadAsset('font', sample('big.ttf', -1))).rejects.toMatchObject({
    status: 400,
  });
  expect(fetcher).not.toHaveBeenCalled();
});

it('reports transmitted bytes and upload completion separately from the server response', async () => {
  const file = sample('原件.cbz', 1 << 20);
  const progress = vi.fn();
  const xhr = {
    upload: {} as { onprogress(e: { loaded: number }): void; onload(): void },
    open: vi.fn(),
    setRequestHeader: vi.fn(),
    send: vi.fn(),
    withCredentials: false,
    response: { bookKey: 'example' },
    status: 201,
    onload: () => {},
  };
  vi.stubGlobal(
    'XMLHttpRequest',
    vi.fn(function () {
      return xhr;
    }),
  );
  const result = api.importBookFile(file, '目标', undefined, progress, undefined, 'selected-file-1234');
  expect(xhr.setRequestHeader).toHaveBeenCalledWith('X-Anx-Upload-Id', 'selected-file-1234');
  expect(xhr.open).toHaveBeenCalledWith('POST', '/api/books/import?groupKey=' + encodeURIComponent('目标'));
  expect(xhr.setRequestHeader).toHaveBeenCalledWith('X-Anx-Client', 'web');
  expect(xhr.setRequestHeader).toHaveBeenCalledWith('X-Anx-File-Size', String(file.size));
  expect(xhr.send).toHaveBeenCalledWith(file);
  expect(xhr.withCredentials).toBe(true);
  xhr.upload.onprogress({ loaded: 123 });
  expect(progress).toHaveBeenLastCalledWith(expect.objectContaining({ loaded: 123, complete: false }));
  xhr.upload.onload();
  expect(progress).toHaveBeenLastCalledWith(expect.objectContaining({ loaded: file.size, complete: true }));
  xhr.onload();
  await expect(result).resolves.toEqual(xhr.response);
});

it('aborts the raw transfer and requests a session check only for an authenticated service rejection', async () => {
  const xhr = {
    upload: {},
    open: vi.fn(),
    setRequestHeader: vi.fn(),
    send: vi.fn(),
    abort: vi.fn(() => xhr.onabort()),
    onabort: () => {},
    onload: () => {},
    onloadend: () => {},
    status: 401,
    response: null as null | { error: string },
  };
  vi.stubGlobal(
    'XMLHttpRequest',
    vi.fn(function () {
      return xhr;
    }),
  );
  const file = sample('原件.epub', 10);
  const checkSession = vi.fn();
  window.addEventListener(sessionCheckEvent, checkSession);
  try {
    const controller = new AbortController();
    const first = api.importBookFile(file, 'g', undefined, vi.fn(), controller.signal);
    controller.abort();
    await expect(first).rejects.toMatchObject({ name: 'AbortError' });
    xhr.onloadend();
    expect(xhr.abort).toHaveBeenCalledTimes(1);
    const gateway = api.importBookFile(file, 'g', undefined, vi.fn());
    xhr.onload();
    await expect(gateway).rejects.toMatchObject({ status: 401, code: 'request_failed' });
    expect(checkSession).not.toHaveBeenCalled();
    const revoked = api.importBookFile(file, 'g', undefined, vi.fn());
    xhr.response = { error: 'unauthorized' };
    xhr.onload();
    await expect(revoked).rejects.toMatchObject({ status: 401, code: 'unauthorized' });
    expect(checkSession).toHaveBeenCalledTimes(1);
  } finally {
    window.removeEventListener(sessionCheckEvent, checkSession);
  }
});

it('pins direct uploads to the original folder creation time, including legacy null timestamps', async () => {
  const fetcher = vi.fn(async (_url: string, _args: RequestInit) => Response.json({ bookKey: '1' }));
  vi.stubGlobal('fetch', fetcher);
  const file = sample('原件.epub', 10);
  const when = '2026-12-29T11:00:00+08:00';
  await api.importBookFile(file, 'group:a', undefined, undefined, undefined, 'new-identifier-01', when);
  await api.importBookFile(file, 'group:b', undefined, undefined, undefined, 'new-identifier-02', '');
  expect(fetcher.mock.calls[0][0]).toBe(
    '/api/books/import?groupKey=group%3Aa&groupCreatedAt=' + encodeURIComponent(when),
  );
  expect(fetcher.mock.calls[1][0]).toBe('/api/books/import?groupKey=group%3Ab&groupCreatedAt=');
});
