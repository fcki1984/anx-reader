import { File as NodeFile } from 'node:buffer';
import { webcrypto } from 'node:crypto';
import * as transport from '../api/client';
import { QueryClient } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import type { CloudBook } from '../api/types';
import { clearShelfImports, shelfImports } from '../api/shelfImports';
import { mockWebLocks } from './uploadLocks';
import { chunkSize, uploadScope } from '../api/uploadTasks';

const destination = { view: 'book' as const, folder: '甲文件夹', destination: 'group:a' };
const file = (name: string) => new File(['本书'], name + '.epub');
const outcome = (bookKey: string, extra = {}) => ({ bookKey, ...extra }) as CloudBook;
const client = new QueryClient();
const report = vi.fn();
function createQueue() {
  return shelfImports(client, report, (e) => (e instanceof ApiError ? e.code : '中断'));
}
afterEach(() => {
  clearShelfImports(client);
  client.clear();
  localStorage.clear();
  report.mockClear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('shares the initial two upload streams between routes, pauses, resumes and cancels individual files', async () => {
  const started = new Map<string, () => void>();
  const calls: string[] = [];
  let active = 0,
    peak = 0;
  vi.stubGlobal('fetch', async (_url: string, request: RequestInit) =>
    request.method === 'DELETE'
      ? Response.json({ cancelled: true })
      : Response.json({ error: 'upload_not_found' }, { status: 404 }),
  );
  vi.spyOn(api, 'importBookFile').mockImplementation(
    (item, group, _repair, progress, signal) =>
      new Promise((resolve, reject) => {
        active++;
        peak = Math.max(peak, active);
        calls.push(item.name);
        progress!({ complete: false, elapsedMs: 1, loaded: 2 });
        signal!.addEventListener(
          'abort',
          () => {
            active--;
            started.delete(item.name);
            reject(signal!.reason);
          },
          { once: true },
        );
        started.set(item.name, () => {
          started.delete(item.name);
          active--;
          progress!({ complete: true, elapsedMs: 3, loaded: item.size });
          resolve(outcome(item.name, { groupKey: group }));
        });
      }),
  );
  const queue = createQueue();
  queue.add(['a', 'b', 'c', 'd', 'e'].map(file), destination, []);
  await vi.waitFor(() => expect(started.size).toBe(2));
  expect(peak).toBe(2);
  const items = queue.getSnapshot().rows;
  expect(createQueue()).toBe(queue);
  expect(items[0]).toMatchObject({ sent: 2, received: 0, phase: 'uploading' });
  queue.pause(items);
  expect(active).toBe(0);
  expect(queue.getSnapshot().rows.every((r) => r.phase === 'paused')).toBe(true);
  queue.cancel([items[4]]);
  queue.resume(items);
  await vi.waitFor(() => expect(started.size).toBe(2));
  expect(report).not.toHaveBeenCalled();
  expect(peak).toBe(2);
  started.get('a.epub')!();
  await vi.waitFor(() => expect(started.has('c.epub')).toBe(true));
  started.get('b.epub')!();
  await vi.waitFor(() => expect(started.has('d.epub')).toBe(true));
  for (const submit of started.values()) submit();
  await vi.waitFor(() => expect(report).toHaveBeenCalledTimes(1));
  expect(calls.filter((n) => n === 'e.epub')).toHaveLength(0);
  expect(report.mock.calls[0][0].summary).toContain('已导入 4 本，已取消 1 本');
  expect(queue.getSnapshot().rows.every((r) => !r.file)).toBe(true);
});

it('keeps duplicate names in different folders separate and pins repairs and retries to their original target', async () => {
  const queue = createQueue();
  const post = vi.spyOn(api, 'importBookFile').mockImplementation(async (item, group, repair) => {
    if (repair) throw new ApiError(400, 'different_edition', '');
    if (item.name === '同名.epub') throw new ApiError(400, 'invalid_book', '');
    if (item.name === '重复.epub') return outcome('dup', { alreadyExists: true });
    if (item.name === '删除.epub') return outcome('trash', { isDeleted: true });
    if (item.name === '补齐.epub') return outcome('missing', { repaired: true, groupKey: 'group:elsewhere' });
    return outcome('new', { groupKey: group });
  });
  vi.stubGlobal('fetch', async () => Response.json({ cancelled: true }));
  queue.add(['同名', '重复', '删除', '补齐'].map(file), destination, []);
  queue.add([file('同名')], { ...destination, folder: '乙文件夹', destination: 'group:b' }, []);
  queue.add([file('错版')], { ...destination, repairKey: 'md5:original' }, []);
  await vi.waitFor(() => expect(report).toHaveBeenCalledOnce());
  expect(report.mock.calls[0][0].summary).toBe(
    '已导入 0 本，已补齐 1 本原件，跳过重复 1 本，1 本仍在回收站，3 本未导入',
  );
  expect(post.mock.calls.find((args) => args[0].name === '错版.epub')!.slice(1, 3)).toEqual([
    undefined,
    'md5:original',
  ]);
  const failures = queue.getSnapshot().rows.filter((row) => row.phase === 'failed');
  expect(failures.map((row) => row.reason)).toEqual(['invalid_book', 'invalid_book', 'different_edition']);
  queue.retry([failures[1]], file('更正'));
  await vi.waitFor(() => expect(report).toHaveBeenCalledTimes(2));
  expect(post.mock.calls.at(-1)!.slice(1, 3)).toEqual(['group:b', undefined]);
  expect(
    queue
      .getSnapshot()
      .rows.filter((row) => row.phase === 'failed')
      .map((r) => r.name),
  ).toEqual(['同名.epub', '错版.epub']);
  expect(report.mock.calls[1][0].details[0]).toContain('更正.epub · 书籍 / 乙文件夹 · 已导入');
});

it('keeps a stale or revoked device from starting queued files, publishing results or following late callbacks', async () => {
  const queue = createQueue();
  const active: AbortSignal[] = [];
  const post = vi
    .spyOn(api, 'importBookFile')
    .mockImplementation(async (item, _group, _repair, _, signal) => {
      active.push(signal!);
      if (item.name === 'a.epub') throw new ApiError(401, 'unauthorized', 'revoked');
      return outcome('late');
    });
  queue.add(['a', 'b', 'c', 'd', 'e'].map(file), destination, []);
  await vi.waitFor(() => expect(active.filter((s) => s.aborted)).toHaveLength(2));
  expect(post).toHaveBeenCalledTimes(2);
  expect(queue.getSnapshot().rows).toHaveLength(0);
  expect(report).not.toHaveBeenCalled();
  expect(createQueue()).not.toBe(queue);
});

it('restores only pending records, never posts on reload, and discards a cancelled task without publishing a book', async () => {
  mockWebLocks();
  const id = 'a'.repeat(32);
  const legacy = uploadScope() + 'corrupt';
  localStorage.setItem(legacy, 'not json');
  const saved = {
    id,
    fileName: '补件.cbz',
    sizeBytes: 4 * chunkSize,
    receivedBytes: chunkSize,
    state: 'uploading',
    target: { purpose: 'import', repairKey: 'md5:original' },
  };
  const fetcher = vi.fn(async (url: string) =>
    Response.json(url === '/api/uploads' ? { records: [saved] } : { cancelled: true }),
  );
  vi.stubGlobal('fetch', fetcher);
  const queue = createQueue();
  await vi.waitFor(() => expect(queue.getSnapshot().rows).toHaveLength(1));
  const [record] = queue.getSnapshot().rows;
  expect(record).toMatchObject({ phase: 'select', repairKey: 'md5:original', view: 'comic' });
  expect(record.file).toBeUndefined();
  expect(record.received).toBe(chunkSize);
  expect(fetcher).toHaveBeenCalledExactlyOnceWith('/api/uploads', expect.objectContaining({ method: 'GET' }));
  queue.cancel([record]);
  await vi.waitFor(() => expect(fetcher).toHaveBeenCalledTimes(2));
  expect(fetcher).toHaveBeenCalledWith('/api/uploads/' + id, expect.objectContaining({ method: 'DELETE' }));
  expect(localStorage.getItem(legacy)).toBe('not json');
  expect(report).not.toHaveBeenCalled();
});

it.each(['refresh', 'retry'])(
  'blocks fresh picker duplicates and stale cancellation of a paused task, then allows takeover by %s',
  async (takeover) => {
    const held = mockWebLocks();
    vi.stubGlobal('crypto', webcrypto);
    const clients = Array.from({ length: 4 }, () => new QueryClient());
    const tab = (i: number) => shelfImports(clients[i], report, String);
    const id = '1'.repeat(32);
    const created = '2026-12-29T11:00:00+08:00';
    const file = new NodeFile([new Uint8Array(4 * chunkSize)], '本书.epub') as unknown as File;
    const target = { purpose: 'import', groupKey: destination.destination, groupCreatedAt: created };
    const key = uploadScope() + id;
    const saved = {
      id,
      fileName: file.name,
      sizeBytes: file.size,
      target,
      folder: '甲文件夹',
      state: 'uploading',
      receivedBytes: 0,
    };
    const parts: { index: number; sha256: string }[] = [];
    let secondVisit = false;
    const receipt = () => ({
      id,
      purpose: 'import',
      fileName: file.name,
      sizeBytes: file.size,
      chunkSize,
      state: 'uploading',
      received: parts,
    });
    const control = vi.fn(async (url: string, init: RequestInit) => {
      if (url === '/api/uploads')
        return Response.json({ records: [{ ...saved, receivedBytes: parts.length * chunkSize }] });
      expect(url.startsWith('/api/uploads/' + id)).toBe(true);
      if (init.method === 'PUT') expect(JSON.parse(String(init.body))).toMatchObject(target);
      if (url.endsWith('/commit'))
        return Response.json({
          ...receipt(),
          state: 'completed',
          result: { bookKey: 'book:1', groupKey: destination.destination },
        });
      return Response.json(receipt());
    });
    vi.stubGlobal('fetch', control);
    const sent: number[] = [];
    vi.spyOn(transport, 'uploadFile').mockImplementation(async (url, _, headers, _progress, signal) => {
      const index = Number(url.split('/').pop());
      if (secondVisit) sent.push(index);
      if (!secondVisit && index !== 0)
        return new Promise((_, reject) =>
          signal!.addEventListener('abort', () => reject(signal!.reason), { once: true }),
        );
      parts.push({ index, sha256: headers['X-Anx-Chunk-Sha256'] });
      return receipt();
    });
    try {
      const a = tab(0),
        stale = tab(1);
      await vi.waitFor(() => {
        expect(a.getSnapshot().rows).toHaveLength(1);
        expect(stale.getSnapshot().rows).toHaveLength(1);
      });
      a.retry(a.getSnapshot().rows, file);
      await vi.waitFor(() => expect(a.getSnapshot().rows[0].received).toBe(chunkSize));
      a.pause(a.getSnapshot().rows);
      expect(held.has(key)).toBe(true);
      const fresh = tab(2);
      stale.cancel(stale.getSnapshot().rows);
      await new Promise((resolve) => setTimeout(resolve, 10));
      expect(fresh.getSnapshot().rows).toHaveLength(0);
      expect(control.mock.calls.some(([, init]) => init.method === 'DELETE')).toBe(false);
      expect(localStorage.getItem(key)).toBeNull();
      const previousLocks = new Set(held);
      const requests = control.mock.calls.length;
      const sends = vi.mocked(transport.uploadFile).mock.calls.length;
      const reselected = new NodeFile([new Uint8Array(4 * chunkSize)], file.name, {
        lastModified: file.lastModified,
      }) as unknown as File;
      fresh.add([reselected], { ...destination, groupCreatedAt: created }, []);
      await vi.waitFor(() => expect(fresh.getSnapshot().rows[0].phase).toBe('failed'));
      expect(fresh.getSnapshot().rows[0].reason).toContain('原页面');
      if (takeover === 'refresh') fresh.cancel(fresh.getSnapshot().rows);
      await new Promise((resolve) => setTimeout(resolve, 10));
      expect(held).toEqual(previousLocks);
      expect(control).toHaveBeenCalledTimes(requests);
      expect(transport.uploadFile).toHaveBeenCalledTimes(sends);
      expect(localStorage.getItem(key)).toBeNull();
      expect(a.getSnapshot().rows[0]).toMatchObject({ phase: 'paused', received: chunkSize });
      report.mockClear();
      a.stop();
      await vi.waitFor(() => expect(held.size).toBe(0));
      secondVisit = true;
      const refreshed = takeover === 'refresh' ? tab(3) : fresh;
      await vi.waitFor(() => expect(refreshed.getSnapshot().rows).toHaveLength(1));
      refreshed.retry(refreshed.getSnapshot().rows, takeover === 'refresh' ? file : undefined);
      await vi.waitFor(() => expect(report).toHaveBeenCalledOnce());
      expect(refreshed.getSnapshot().rows[0].phase).toBe('imported');
      expect(sent.sort()).toEqual([1, 2, 3]);
      expect(localStorage.getItem(key)).toBeNull();
      expect(held.size).toBe(0);
    } finally {
      for (const q of clients) {
        clearShelfImports(q);
        q.clear();
      }
    }
  },
);

it('resumes an older small chunked import, keeping a mismatched selection out of the original task', async () => {
  vi.stubGlobal('crypto', webcrypto);
  mockWebLocks();
  const id = 'small-original-pre-upgrade';
  const file = new NodeFile(['A'], '早期.fb2') as unknown as File;
  const wrong = new NodeFile(['B'], file.name) as unknown as File;
  const saved = {
    id,
    fileName: file.name,
    sizeBytes: file.size,
    receivedBytes: file.size,
    state: 'uploading',
    target: { purpose: 'import', groupKey: destination.destination },
  };
  const received = [{ index: 0, sha256: '559aead08264d5795d3909718cdd05abd49572e84fe55590eef31a88a08fdffd' }];
  const receipt = { ...saved, purpose: 'import', chunkSize, received };
  const methods: string[] = [];
  const direct = vi.spyOn(api, 'importBookFile');
  const chunks = vi.spyOn(transport, 'uploadFile');
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    methods.push(init.method!);
    if (url === '/api/uploads') return Response.json({ records: [saved] });
    expect(url).toContain(id);
    return Response.json(
      url.endsWith('/commit') ? { ...receipt, state: 'completed', result: { bookKey: 'accepted' } } : receipt,
    );
  });
  const queue = createQueue();
  await vi.waitFor(() => expect(queue.getSnapshot().rows).toHaveLength(1));
  queue.retry(queue.getSnapshot().rows, wrong);
  await vi.waitFor(() => expect(queue.getSnapshot().rows[0].reason).toBe('chunk_conflict'));
  expect(methods).toEqual(['GET', 'GET']);
  queue.retry(queue.getSnapshot().rows, file);
  await vi.waitFor(() => expect(queue.getSnapshot().rows[0].phase).toBe('imported'));
  expect(methods).toEqual(['GET', 'GET', 'GET', 'PUT', 'POST']);
  expect(direct).not.toHaveBeenCalled();
  expect(chunks).not.toHaveBeenCalled();
});

it('accepts UTF-8 Markdown and TXT through the same file queue without rewriting their contents', async () => {
  const post = vi.spyOn(api, 'importBookFile').mockImplementation(async (item, group) =>
    outcome(item.name, { groupKey: group }));
  const files = ['长篇.MD', '续篇.MarkDown', '第三篇.txt'].map(name =>
    new File(['# 标题\r\n<script>字面内容</script>'], name));
  const queue = createQueue();
  queue.add(files, destination, []);
  await vi.waitFor(() => expect(report).toHaveBeenCalledOnce());
  expect(post).toHaveBeenCalledTimes(3);
  files.forEach(item => expect(post.mock.calls.some(([file]) => file === item)).toBe(true));
  expect(queue.getSnapshot().rows.every(row => row.phase === 'imported')).toBe(true);
});
