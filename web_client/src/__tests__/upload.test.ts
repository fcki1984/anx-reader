import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';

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
  const book = sample('原件.epub', 2 ** 31);
  const text = sample('卷一.TXT', 32 << 20);
  const font = sample('字体.ttf', 1200000);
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

it('rejects empty or oversized uploads before making a request', async () => {
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  await expect(api.importBookFile(sample('empty.epub', 0))).rejects.toMatchObject({ status: 400 });
  await expect(api.importBookFile(sample('big.epub', 2 ** 31 + 1))).rejects.toMatchObject({ status: 413 });
  await expect(api.importBookFile(sample('big.TXT', (32 << 20) + 1))).rejects.toMatchObject({ status: 413 });
  await expect(api.uploadAsset('font', sample('big.ttf', 2 ** 31 + 1))).rejects.toMatchObject({
    status: 413,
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
  const result = api.importBookFile(file, '目标', undefined, progress);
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
