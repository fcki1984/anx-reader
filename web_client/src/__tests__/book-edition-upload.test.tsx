import { File as NodeFile } from 'node:buffer';
import { webcrypto } from 'node:crypto';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import * as client from '../api/client';
import { chunkSize, stopUploads } from '../api/uploadTasks';
import type { CloudBook } from '../api/types';
import { BookEdition } from '../components/BookEdition';

afterEach(() => {
  stopUploads();
  localStorage.clear();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it.each(['new', 'repair', 'same', 'duplicate'])(
  'previews %s with one body and saves only after explicit confirmation',
  async (relation) => {
    vi.stubGlobal('crypto', webcrypto);
    vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
    const dialog = Object.getPrototypeOf(document.createElement('dialog'));
    const previous = [dialog.showModal, dialog.close];
    dialog.showModal = dialog.close = vi.fn();
    const target = document.createElement('div');
    const root = createRoot(target);
    const query = new QueryClient();
    const done = vi.fn();
    const book = {
      title: '旧书',
      bookKey: 'book:1',
      serverSeq: 83,
      filePath: 'old.epub',
      format: 'epub',
    } as CloudBook;
    const file = new NodeFile(['原件'], '新版.epub');
    const posted: unknown[] = [];
    let id = '',
      committed = false,
      confirmed = false;
    const parts: { index: number; sha256: string }[] = [];
    const receipt = () => ({
      id,
      purpose: 'edition',
      fileName: file.name,
      sizeBytes: file.size,
      received: parts,
      chunkSize,
      state: confirmed ? 'completed' : committed ? 'preview' : 'uploading',
      result: confirmed
        ? { bookKey: relation === 'repair' ? 'book:1' : 'book:2' }
        : committed
          ? { relation, compatible: true, noteCount: 2, annotationCount: 1, otherTitle: '另一本' }
          : undefined,
    });
    const direct = vi.spyOn(client.api, 'importBookFile');
    const send = vi.spyOn(client, 'uploadFile').mockImplementation(async (url, part, headers) => {
      expect(url).toBe('/api/uploads/' + id + '/parts/0');
      expect(part.size).toBe(file.size);
      parts.push({ index: 0, sha256: headers['X-Anx-Chunk-Sha256'] });
      return receipt();
    });
    const fetcher = vi.fn(async (path: string, init: RequestInit) => {
      if (path === '/api/uploads') return Response.json({ records: [] });
      if (init.method === 'PUT') {
        id = path.split('/').pop()!;
        expect(JSON.parse(String(init.body))).toEqual({
          purpose: 'edition',
          fileName: file.name,
          sizeBytes: file.size,
          bookKey: book.bookKey,
          bookVersion: 83,
        });
      } else if (path.endsWith('/commit')) {
        committed = true;
      } else if (path.endsWith('/confirm')) {
        confirmed = true;
        posted.push(JSON.parse(String(init.body)));
        throw new TypeError('confirm response lost');
      } else if (init.method === 'DELETE') {
        return Response.json({ cancelled: true });
      } else {
        expect(init.method).toBe('GET');
      }
      return Response.json(receipt());
    });
    vi.stubGlobal('fetch', fetcher);
    try {
      await act(async () =>
        root.render(
          <QueryClientProvider client={query}>
            <BookEdition book={book} close={vi.fn()} done={done} />
          </QueryClientProvider>,
        ),
      );
      const input = target.querySelector<HTMLInputElement>('input[type=file]')!;
      expect(input.accept.split(',')).toEqual(expect.arrayContaining(['.txt', '.md', '.markdown']));
      Object.defineProperty(input, 'files', { value: [file] });
      await act(async () => {
        input.dispatchEvent(new Event('change', { bubbles: true }));
        await vi.waitFor(() => expect(committed).toBe(true));
      });
      expect(send).toHaveBeenCalledOnce();
      expect(direct).not.toHaveBeenCalled();
      expect(posted).toEqual([]);
      expect(done).not.toHaveBeenCalled();
      if (relation === 'same' || relation === 'duplicate') {
        expect(target.textContent).toContain(relation === 'same' ? '无需另存' : '不会重复导入');
        expect(target.querySelectorAll('button')).toHaveLength(1);
      } else {
        const label = relation === 'repair' ? '补回原件' : '保留旧书并另存新版';
        const button = [...target.querySelectorAll('button')].find((item) => item.textContent === label)!;
        if (relation === 'new') {
          const checkboxes = target.querySelectorAll<HTMLInputElement>('input[type=checkbox]');
          await act(async () => {
            checkboxes[0].click();
          });
        }
        await act(async () => {
          button.click();
          button.click();
        });
        expect(posted).toEqual([
          relation === 'new' ? { relation, copyProgress: true, copyNotes: false } : { relation },
        ]);
        expect(done).toHaveBeenCalledOnce();
        expect(send).toHaveBeenCalledOnce();
        expect(direct).not.toHaveBeenCalled();
      }
    } finally {
      await act(async () => root.unmount());
      query.clear();
      [dialog.showModal, dialog.close] = previous;
    }
    if (!confirmed) expect(fetcher.mock.calls.at(-1)?.[1].method).toBe('DELETE');
  },
);
