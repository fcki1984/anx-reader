import { File as NodeFile } from 'node:buffer';
import { createHash, webcrypto } from 'node:crypto';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import * as client from '../api/client';
import { mockWebLocks } from './uploadLocks';
import { reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import {
  availableUploads,
  chunkSize,
  stopUploads,
  uploadSlot,
  UploadTask,
  type Transfer,
} from '../api/uploadTasks';

const target = { purpose: 'import' as const, groupKey: 'group:target' };
const fileFrom = (parts: Uint8Array[], name = '原件.cbz') => new NodeFile(parts, name) as unknown as File;
const zeroes = new Uint8Array(chunkSize);
const hash = (bytes: Uint8Array) => createHash('sha256').update(bytes).digest('hex');
const blockHash = hash(zeroes);
const signal = () => new AbortController().signal;
const tick = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
function manifest(task: UploadTask, state = 'uploading', received: { index: number; sha256: string }[] = []) {
  const { id, fileName, sizeBytes, target } = task.record;
  return { id, fileName, sizeBytes, purpose: target.purpose, chunkSize, received, state };
}

beforeEach(() => {
  vi.stubGlobal('crypto', webcrypto);
  mockWebLocks();
});
afterEach(() => {
  stopUploads();
  localStorage.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('bounds concurrent work, verifies missing receipts, and polls a lost commit instead of committing twice', async () => {
  const last = new Uint8Array([5, 6, 7]);
  const file = fileFrom([zeroes, zeroes, zeroes, zeroes, zeroes, last]);
  const task = new UploadTask(file, target, '漫画');
  const sent = [0, 0, 0, 0, 0, 0];
  let release!: () => void;
  const firstWave = new Promise<void>((resolve) => {
    release = resolve;
  });
  const received = new Map<number, string>();
  let inflight = 0,
    peak = 0,
    commits = 0,
    lookups = 0,
    resultReads = 0;
  let state = 'uploading';
  const status = () => ({
    ...manifest(
      task,
      state,
      Array.from(received, ([index, sha256]) => ({ index, sha256 })),
    ),
    result: state === 'completed' ? { bookKey: 'md5:example' } : undefined,
  });
  const reader = vi.spyOn(file, 'arrayBuffer').mockRejectedValue(new Error('whole file was copied'));
  const apiPaths: string[] = [];
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    apiPaths.push(url);
    if (init.method === 'PUT') {
      expect(JSON.parse(String(init.body))).toEqual({ ...target, fileName: file.name, sizeBytes: file.size });
    } else if (init.method === 'POST') {
      expect(url).toBe('/api/uploads/' + task.record.id + '/commit');
      commits++;
      state = 'processing';
      throw new TypeError('acknowledgement lost');
    } else {
      lookups++;
      if (state === 'processing' && ++resultReads > 1) state = 'completed';
    }
    return Response.json(status());
  });
  vi.spyOn(client, 'uploadFile').mockImplementation(async (url, part, headers, progress, _, method) => {
    const index = Number(url.split('/').pop());
    expect(method).toBe('PUT');
    expect(part.size).toBe(index === 5 ? last.length : chunkSize);
    const sha = headers['X-Anx-Chunk-Sha256'];
    expect(sha).toBe(index === 5 ? hash(last) : blockHash);
    sent[index]++;
    inflight++;
    peak = Math.max(peak, inflight);
    progress({ loaded: part.size, elapsedMs: 1, complete: true });
    if (inflight === 2) release();
    await firstWave;
    inflight--;
    if (index === 5 && sent[index] === 1) throw new client.ApiError(503, 'request_failed', 'offline');
    received.set(index, sha);
    if (index === 2) throw new client.ApiError(0, 'upload_interrupted', 'acknowledgement lost');
    return status();
  });
  const updates: Transfer[] = [];
  await expect(task.send(file, signal(), (p) => updates.push(p))).rejects.toMatchObject({
    code: 'upload_interrupted',
  });
  expect(sent).toEqual([1, 1, 1, 1, 1, 1]);
  expect(commits).toBe(0);
  // Only an explicit retry can send the missing part.
  const result = await task.send(file, signal(), (p) => updates.push(p));
  expect(peak).toBe(2);
  expect(sent).toEqual([1, 1, 1, 1, 1, 2]);
  expect(commits).toBe(1);
  expect(lookups).toBe(5);
  expect(new Set(apiPaths).size).toBe(2);
  expect(result.result).toEqual({ bookKey: 'md5:example' });
  expect(updates.at(-1)).toMatchObject({
    phase: 'processing',
    sent: file.size,
    received: file.size,
    transferred: last.length,
  });
  expect(updates.some((p) => p.sent > p.received)).toBe(true);
  expect(reader).not.toHaveBeenCalled();
});

it('opens one 8 MB book as four checked parallel parts, accepting out-of-order receipts', async () => {
  const blocks = [1, 2, 3, 4].map((n) => new Uint8Array(2_000_000).fill(n));
  const file = fileFrom(blocks, '分块.epub');
  const task = new UploadTask(file, target);
  const hashes = blocks.map(hash);
  const accepted: number[] = [];
  const status = (state = 'uploading') => ({
    ...manifest(task, state, accepted.map((index) => ({ index, sha256: hashes[index] }))),
    chunkSize: 2_000_000,
  });
  let commits = 0;
  vi.stubGlobal('fetch', async (path: string, init: RequestInit) => {
    if (init.method === 'PUT') {
      expect(JSON.parse(String(init.body))).toEqual({
        ...target, fileName: file.name, sizeBytes: 8_000_000, chunkSize: 2_000_000,
      });
      return Response.json(status());
    }
    expect(path).toBe('/api/uploads/' + task.record.id + '/commit');
    expect(accepted).toEqual([1, 2, 3, 0]);
    commits++;
    return Response.json({ ...status('completed'), result: { bookKey: 'book:2' } });
  });
  let done!: () => void;
  const last = new Promise<void>((resolve) => { done = resolve; });
  const send = vi.spyOn(client, 'uploadFile').mockImplementation(async (path, part, headers, progress) => {
    const index = Number(path.split('/').pop());
    expect(part.size).toBe(2_000_000);
    expect(headers['X-Anx-Chunk-Sha256']).toBe(hashes[index]);
    expect(hash(new Uint8Array(await part.arrayBuffer()))).toBe(hashes[index]);
    progress({ loaded: part.size, elapsedMs: 1, complete: true });
    if (index === 0) await last;
    accepted.push(index);
    if (index === 3) done();
    return status();
  });
  const progress: Transfer[] = [];
  await task.send(file, signal(), (p) => progress.push(p));
  expect(commits).toBe(1);
  expect(send).toHaveBeenCalledTimes(4);
  expect(progress.some((p) => p.sent === file.size && p.received < file.size)).toBe(true);
  expect(progress.at(-1)).toMatchObject({ sent: file.size, received: file.size, transferred: file.size });
});

it('refuses to upload with a stale server part size or a corrupt cloud manifest', async () => {
  const file = fileFrom([new Uint8Array(1_000_000)]);
  const task = new UploadTask(file, target);
  const post = vi.spyOn(client, 'uploadFile');
  vi.stubGlobal('fetch', async (path: string) => path === '/api/uploads'
    ? Response.json({ records: [{ ...task.record, chunkSize: 499_999, state: 'uploading', receivedBytes: 0 }] })
    : Response.json(manifest(task)));
  await expect(availableUploads()).rejects.toMatchObject({ code: 'invalid_receipt' });
  await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'invalid_receipt' });
  expect(post).not.toHaveBeenCalled();
});

it('rechecks all acknowledged slices after refresh and never splices a same-name, equal-size different file', async () => {
  const file = fileFrom([zeroes, zeroes, new Uint8Array([3])]);
  const task = new UploadTask(file, target, '原文件夹');
  const partial = [
    { index: 2, sha256: hash(new Uint8Array([3])) },
    { index: 0, sha256: blockHash },
  ];
  // A pre-upgrade task has no chunkSize field. New uploads of this same
  // size would use 4 MiB, but these old hashes refer to 8 MiB slices.
  const saved = { ...task.record, chunkSize: undefined, state: 'uploading', receivedBytes: chunkSize + 1 };
  const events: string[] = [];
  vi.stubGlobal('fetch', async (path: string, options: RequestInit) => {
    if (path === '/api/uploads') return Response.json({ records: [saved] });
    events.push(options.method!);
    if (options.method === 'PUT') expect(new Headers(options.headers).get('if-match')).toBe('*');
    if (path.endsWith('/commit'))
      return Response.json({
        ...manifest(task, 'completed', [...partial, { index: 1, sha256: blockHash }]),
        result: { repaired: true, bookKey: 'book:1' },
      });
    return Response.json(manifest(task, 'uploading', partial));
  });
  const sender = vi.spyOn(client, 'uploadFile').mockImplementation(async (url) => {
    expect(url).toMatch(/\/parts\/1$/);
    return manifest(task, 'uploading', [...partial, { index: 1, sha256: blockHash }]);
  });
  const wrong = fileFrom([new Uint8Array(chunkSize).fill(1), zeroes, new Uint8Array([3])]);
  const restored = new UploadTask(file, target, '原文件夹', (await availableUploads())[0]);
  await expect(restored.send(wrong, signal(), vi.fn())).rejects.toMatchObject({ code: 'chunk_conflict' });
  expect(sender).not.toHaveBeenCalled();
  expect(events).toEqual(['GET']);
  const progress = vi.fn();
  const result = await restored.send(file, signal(), progress);
  expect(progress).toHaveBeenLastCalledWith(
    expect.objectContaining({
      received: file.size,
      transferred: chunkSize,
      phase: 'processing',
    }),
  );
  expect(result.result).toEqual({ repaired: true, bookKey: 'book:1' });
  expect(events).toEqual(['GET', 'GET', 'PUT', 'POST']);
  expect(sender).toHaveBeenCalledTimes(1);
});

it('requires a receipt scoped to this device and library and never restarts under another identity', async () => {
  const file = fileFrom([new Uint8Array([123])], '书.epub');
  let device = 'initial';
  vi.stubGlobal('fetch', async (path: string, init: RequestInit) => {
    if (path === '/api/auth/me') return Response.json({ deviceId: device, libraryId: 'A', generation: 'v1' });
    const h = new Headers(init.headers);
    expect(h.get('X-Anx-Device')).toBe('initial');
    expect(h.get('X-Anx-Library')).toBe('A');
    expect(h.get('X-Anx-Generation')).toBe('v1');
    return Response.json({ error: 'upload_write_failed' }, { status: 507 });
  });
  await client.api.me();
  const task = new UploadTask(file, target);
  await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({ status: 507 });
  device = 'replacement';
  await client.api.me();
  await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({ name: 'AbortError' });
});

it('uses a single small-file POST and looks up the direct receipt before any retry', async () => {
  const file = fileFrom([new Uint8Array([123])], '补件.epub');
  const task = new UploadTask(file, { purpose: 'import', repairKey: 'md5:one' });
  const send = vi
    .spyOn(client.api, 'importBookFile')
    .mockRejectedValue(new client.ApiError(0, 'upload_interrupted', 'ack lost'));
  const get = vi.fn(async () =>
    Response.json({
      ...manifest(task, 'completed'),
      result: { repaired: true, bookKey: 'md5:one' },
    }),
  );
  vi.stubGlobal('fetch', get);
  const result = await task.direct(file, signal(), vi.fn());
  expect(send).toHaveBeenCalledExactlyOnceWith(
    file,
    undefined,
    'md5:one',
    expect.any(Function),
    expect.anything(),
    task.record.id,
    undefined,
  );
  expect(get).toHaveBeenCalledExactlyOnceWith(
    '/api/uploads/' + task.record.id,
    expect.objectContaining({ method: 'GET' }),
  );
  expect(result).toMatchObject({ repaired: true });
  await expect(
    task.direct(fileFrom([new Uint8Array([11])], file.name), signal(), vi.fn()),
  ).rejects.toMatchObject({ code: 'chunk_conflict' });
});

it('shares three preparation slots, drops queued aborted work, and releases every slot', async () => {
  const start = vi.fn();
  const controller = new AbortController();
  const transfers = Array.from({ length: 3 }, () =>
    uploadSlot(signal(), async () => {
      await tick(20);
      start();
    }),
  );
  const skip = uploadSlot(controller.signal, async () => {
    throw new Error('an aborted job was started');
  });
  const last = uploadSlot(signal(), async () => start());
  controller.abort();
  await expect(skip).rejects.toMatchObject({ name: 'AbortError' });
  expect(start).not.toHaveBeenCalled();
  await Promise.all([...transfers, last]);
  expect(start).toHaveBeenCalledTimes(4);
});

it('rejects invalid and inexact byte counts before opening a resumable task', async () => {
  const open = vi.fn();
  vi.stubGlobal('fetch', open);
  for (const [name, size] of [
    ['大.epub', Number.MAX_SAFE_INTEGER + 1],
    ['大.txt', -1],
  ] as const) {
    const file = { name, size } as File;
    const task = new UploadTask(file, target);
    await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({
      code: size > Number.MAX_SAFE_INTEGER ? 'upload_size_unrepresentable' : 'invalid_size',
    });
  }
  expect(open).not.toHaveBeenCalled();
});

it('retries the same small-file ID if an interrupted direct stream disappears during polling', async () => {
  const file = fileFrom([new Uint8Array([33])], '书.epub');
  const task = new UploadTask(file, target);
  const post = vi
    .spyOn(client.api, 'importBookFile')
    .mockRejectedValueOnce(new client.ApiError(0, 'upload_interrupted', 'offline'))
    .mockResolvedValueOnce({ bookKey: 'accepted' } as Awaited<ReturnType<typeof client.api.importBookFile>>);
  const get = vi
    .fn()
    .mockResolvedValueOnce(Response.json(manifest(task, 'processing')))
    .mockResolvedValueOnce(Response.json({ error: 'upload_not_found' }, { status: 404 }));
  get.mockResolvedValueOnce(Response.json({ error: 'upload_not_found' }, { status: 404 }));
  vi.stubGlobal('fetch', get);
  await expect(task.direct(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'upload_interrupted' });
  expect(post).toHaveBeenCalledOnce();
  const result = await task.direct(file, signal(), vi.fn());
  expect(get).toHaveBeenCalledTimes(3);
  expect(post.mock.calls.map((args) => args[5])).toEqual([task.record.id, task.record.id]);
  expect(result.bookKey).toBe('accepted');
});

it('opens a selection beyond 2 GiB in bounded slices and aborts in-flight parts without committing', async () => {
  const chunkSize = 16 * 1024 ** 2;
  const file = fileFrom([zeroes]);
  Object.defineProperty(file, 'size', { value: 2 ** 31 + chunkSize });
  const piece = file.slice(0, chunkSize);
  // Model 129 reads of the same block without allocating or hashing 2 GiB in CI.
  const read = vi.spyOn(piece, 'arrayBuffer').mockResolvedValue(new ArrayBuffer(chunkSize));
  vi.spyOn(crypto.subtle, 'digest').mockResolvedValue(new ArrayBuffer(32));
  const whole = vi.spyOn(file, 'arrayBuffer').mockRejectedValue(new Error('whole file was copied'));
  const slice = vi.spyOn(file, 'slice').mockImplementation(() => piece);
  const task = new UploadTask(file, target);
  const controller = new AbortController();
  const control = vi.fn(async (_url: string, init: RequestInit) =>
    init.method === 'DELETE' ? Response.json({ cancelled: true }) : Response.json({ ...manifest(task), chunkSize }),
  );
  vi.stubGlobal('fetch', control);
  const parts = vi
    .spyOn(client, 'uploadFile')
    .mockImplementation(
      (_url, _body, _headers, _update, signal) =>
        new Promise((_, reject) =>
          signal!.addEventListener('abort', () => reject(signal!.reason), { once: true }),
        ),
    );
  const sending = task.send(file, controller.signal, vi.fn());
  await vi.waitFor(() => expect(parts).toHaveBeenCalledTimes(2));
  controller.abort();
  await expect(sending).rejects.toMatchObject({ name: 'AbortError' });
  await task.discard();
  const count = file.size / chunkSize;
  expect(read).toHaveBeenCalledTimes(count);
  expect(slice.mock.calls.slice(0, count)).toEqual(
    Array.from({ length: count }, (_, i) => [i * chunkSize, (i + 1) * chunkSize]),
  );
  expect(slice.mock.calls.slice(count)).toEqual([
    [0, chunkSize],
    [chunkSize, 2 * chunkSize],
  ]);
  expect(whole).not.toHaveBeenCalled();
  expect(control.mock.calls.map((args) => args[1].method)).toEqual(['PUT', 'DELETE']);
});

it('does not claim, confirm or delete another tab’s preview even if both tabs saw the same saved ID', async () => {
  const file = fileFrom([new Uint8Array([5])], '新版.epub');
  const spec = { purpose: 'edition' as const, bookKey: 'book:1', bookVersion: 4 };
  const owner = new UploadTask(file, spec);
  const other = new UploadTask(file, spec, undefined, owner.record);
  const received = [{ index: 0, sha256: hash(new Uint8Array([5])) }];
  const fetcher = vi.fn(async (path: string) => {
    if (path === '/api/uploads')
      return Response.json({
        records: [{ ...owner.record, state: 'preview', receivedBytes: file.size }],
      });
    if (path.endsWith('/commit'))
      return Response.json({
        ...manifest(owner, 'preview', received),
        result: { relation: 'new', compatible: true, noteCount: 0, annotationCount: 0 },
      });
    if (path.endsWith('/confirm'))
      return Response.json({
        ...manifest(owner, 'completed', received),
        result: { bookKey: 'book:2' },
      });
    return Response.json(manifest(owner));
  });
  vi.stubGlobal('fetch', fetcher);
  vi.spyOn(client, 'uploadFile').mockResolvedValue(manifest(owner, 'uploading', received));
  await owner.send(file, signal(), vi.fn());
  expect(await availableUploads()).toHaveLength(0);
  const fromPicker = new UploadTask(file, spec);
  await expect(fromPicker.send(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'upload_in_use' });
  await fromPicker.discard();
  await expect(other.send(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'upload_in_use' });
  await expect(other.confirm({ relation: 'new' }, signal())).rejects.toMatchObject({ code: 'upload_in_use' });
  await other.discard();
  expect(fetcher).toHaveBeenCalledTimes(3);
  await owner.confirm({ relation: 'new' }, signal());
  expect(fetcher).toHaveBeenCalledTimes(4);
});

it('distinguishes the last byte, repair and edition targets even for equal file metadata', async () => {
  const make = (end: number) =>
    new NodeFile([zeroes, new Uint8Array([end])], '同名.epub', {
      lastModified: 12345,
    }) as unknown as File;
  const first = make(1);
  const changed = make(2);
  const owner = new UploadTask(first, target);
  const requests = vi.fn(async (_url: string, init: RequestInit) =>
    init.method === 'DELETE'
      ? Response.json({ cancelled: true })
      : Response.json({ error: 'upload_write_failed' }, { status: 507 }),
  );
  vi.stubGlobal('fetch', requests);
  await expect(owner.send(first, signal(), vi.fn())).rejects.toMatchObject({ status: 507 });
  const cases: [File, (typeof owner.record)['target']][] = [
    [changed, target],
    [first, { purpose: 'import', repairKey: 'book:1' }],
    [first, { purpose: 'edition', bookKey: 'book:1', bookVersion: 4 }],
    [first, { ...target, groupCreatedAt: '2026-12-29T12:00:00Z' }],
  ];
  for (const [file, spec] of cases) {
    const separate = new UploadTask(file, spec);
    await expect(separate.send(file, signal(), vi.fn())).rejects.toMatchObject({ status: 507 });
    await separate.discard();
    expect(requests).toHaveBeenLastCalledWith(
      '/api/uploads/' + separate.record.id,
      expect.objectContaining({ method: 'DELETE' }),
    );
    expect(
      requests.mock.calls.some(([url, init]) => url.endsWith(owner.record.id) && init.method === 'DELETE'),
    ).toBe(false);
  }
  const exact = new UploadTask(first, target);
  await expect(exact.send(make(1), signal(), vi.fn())).rejects.toMatchObject({ code: 'upload_in_use' });
  await exact.discard();
  expect(requests).toHaveBeenCalledTimes(1 + 2 * cases.length);
  const contentKey = new Headers(requests.mock.calls[0][1].headers).get('x-anx-upload-content')!;
  expect(contentKey).toMatch(/^[0-9a-f]{64}$/);
  owner.abandon();
  await tick(0);
  const saved = { ...owner.record, contentKey };
  const wrong = new UploadTask(changed, target, undefined, saved);
  await expect(wrong.send(changed, signal(), vi.fn())).rejects.toMatchObject({ code: 'chunk_conflict' });
  wrong.abandon();
  expect(requests).toHaveBeenCalledTimes(1 + 2 * cases.length);
});

it('resumes cloud records without Web Locks and never inspects obsolete browser task storage', async () => {
  vi.stubGlobal('navigator', { locks: undefined });
  const file = fileFrom([new Uint8Array([2])]);
  const legacy = new UploadTask(file, target).record;
  const key = client.libraryStorageKey('upload.v1.' + (client.currentDeviceId() ?? '')) + ':' + legacy.id;
  localStorage.setItem(key, JSON.stringify(legacy));
  const read = vi.spyOn(Storage.prototype, 'getItem');
  const enumerate = vi.spyOn(Storage.prototype, 'key');
  const write = vi.spyOn(Storage.prototype, 'setItem');
  const erase = vi.spyOn(Storage.prototype, 'removeItem');
  const cloud = new UploadTask(file, target);
  const received = [{ index: 0, sha256: hash(new Uint8Array([2])) }];
  const fetcher = vi.fn(async (path: string) => {
    if (path === '/api/uploads')
      return Response.json({
        records: [{ ...cloud.record, state: 'uploading', receivedBytes: 1 }],
      });
    expect(path).toContain(cloud.record.id);
    return Response.json(
      path.endsWith('/commit')
        ? { ...manifest(cloud, 'completed', received), result: { bookKey: 'ok' } }
        : manifest(cloud, 'uploading', received),
    );
  });
  vi.stubGlobal('fetch', fetcher);
  const send = vi.spyOn(client, 'uploadFile');
  const records = await availableUploads();
  expect(records.map((r) => r.id)).toEqual([cloud.record.id]);
  expect(fetcher).toHaveBeenCalledOnce();
  const resumed = new UploadTask(file, target, undefined, records[0]);
  await resumed.send(file, signal(), vi.fn());
  expect(send).not.toHaveBeenCalled();
  for (const storage of [read, enumerate, write, erase]) expect(storage).not.toHaveBeenCalled();
});

it('never recreates an expired or cancelled cloud task from a stale row', async () => {
  const file = fileFrom([new Uint8Array([2])]);
  const saved = new UploadTask(file, target).record;
  const resumed = new UploadTask(file, target, undefined, saved);
  const get = vi.fn(async () => Response.json({ error: 'upload_not_found' }, { status: 404 }));
  vi.stubGlobal('fetch', get);
  const send = vi.spyOn(client, 'uploadFile');
  await expect(resumed.send(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'upload_not_found' });
  expect(get).toHaveBeenCalledExactlyOnceWith(
    '/api/uploads/' + saved.id,
    expect.objectContaining({ method: 'GET' }),
  );
  expect(send).not.toHaveBeenCalled();
});

it('retains accepted parts on retryable storage failure, and retries assembly only after the user acts', async () => {
  const file = fileFrom([new Uint8Array([1])]);
  const task = new UploadTask(file, target);
  const received = [{ index: 0, sha256: hash(new Uint8Array([1])) }];
  let commits = 0;
  const failure = {
    ...manifest(task, 'failed', received),
    status: 507,
    error: 'upload_write_failed',
    retryable: true,
  };
  vi.stubGlobal('fetch', async (path: string, init: RequestInit) => {
    if (path.endsWith('/commit')) {
      commits++;
      return Response.json(
        commits === 1
          ? failure
          : { ...manifest(task, 'completed', received), result: { bookKey: 'accepted' } },
      );
    }
    return Response.json(init.method === 'GET' ? failure : manifest(task));
  });
  const put = vi.spyOn(client, 'uploadFile').mockResolvedValue(manifest(task, 'uploading', received));
  await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({ status: 507 });
  expect(task.expired).toBe(false);
  expect(commits).toBe(1);
  const result = await task.send(file, signal(), vi.fn());
  expect(result.result).toEqual({ bookKey: 'accepted' });
  expect(commits).toBe(2);
  expect(put).toHaveBeenCalledOnce();
});

it('does not count a malformed 2xx or a receipt for a different repair book as imported', async () => {
  const file = fileFrom([new Uint8Array([9])]);
  const repair = new UploadTask(file, { purpose: 'import', repairKey: 'md5:original' });
  const post = vi
    .spyOn(client.api, 'importBookFile')
    .mockResolvedValue({ error: 'gateway' } as unknown as Awaited<
      ReturnType<typeof client.api.importBookFile>
    >);
  const get = vi.fn(async () =>
    Response.json({
      ...manifest(repair, 'completed'),
      result: { bookKey: 'md5:different' },
    }),
  );
  vi.stubGlobal('fetch', get);
  await expect(repair.direct(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'invalid_receipt' });
  expect(post).toHaveBeenCalledOnce();
  expect(get).toHaveBeenCalledOnce();
  const task = new UploadTask(file, target);
  const received = [{ index: 0, sha256: hash(new Uint8Array([9])) }];
  vi.spyOn(client, 'uploadFile').mockResolvedValue(manifest(task, 'uploading', received));
  vi.stubGlobal('fetch', async (path: string) =>
    Response.json(
      path.endsWith('/commit') ? { ...manifest(task, 'completed', received), result: {} } : manifest(task),
    ),
  );
  await expect(task.send(file, signal(), vi.fn())).rejects.toMatchObject({ code: 'invalid_receipt' });
});

it('continues checking a long assembly past two minutes without a second commit', async () => {
  const file = fileFrom([new Uint8Array([33])]);
  const task = new UploadTask(file, target);
  const received = [{ index: 0, sha256: hash(new Uint8Array([33])) }];
  let now = Date.now(),
    commits = 0,
    checks = 0;
  vi.spyOn(Date, 'now').mockImplementation(() => now);
  vi.spyOn(client, 'uploadFile').mockResolvedValue(manifest(task, 'uploading', received));
  vi.stubGlobal('fetch', async (path: string, init: RequestInit) => {
    if (init.method === 'PUT') return Response.json(manifest(task));
    if (path.endsWith('/commit')) commits++;
    if (init.method === 'GET') { now += 121000; checks++; }
    return Response.json(
      checks === 2
        ? { ...manifest(task, 'completed', received), result: { bookKey: 'accepted' } }
        : manifest(task, 'processing', received),
    );
  });
  const receipt = await task.send(file, signal(), vi.fn());
  expect(receipt.result).toEqual({ bookKey: 'accepted' });
  expect(commits).toBe(1);
});

it('drops an old upload visit even after reconnecting to the same login', async () => {
  const file = fileFrom([new Uint8Array([3])]);
  const task = new UploadTask(file, target);
  const post = vi.spyOn(client.api, 'importBookFile');
  const get = vi.fn();
  vi.stubGlobal('fetch', get);
  reportConnectionLoss();
  resumeCloud();
  await expect(task.direct(file, signal(), vi.fn())).rejects.toMatchObject({ name: 'AbortError' });
  expect(post).not.toHaveBeenCalled();
  expect(get).not.toHaveBeenCalled();
});
