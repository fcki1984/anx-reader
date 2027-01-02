import { webcrypto } from 'node:crypto';
import { afterEach, expect, it, vi } from 'vitest';
import { uploadEstimate } from '../api/shelfImports';
import { chunkSize, partSizeFor, shouldChunk } from '../api/uploadTasks';
import { maxParallelParts, TransferRate, UploadScheduler } from '../api/uploadScheduler';

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('splits a single 1–8 MB import evenly and keeps all supported parts far under the proxy limit', () => {
  vi.stubGlobal('crypto', webcrypto);
  expect(shouldChunk(999_999)).toBe(false);
  expect(shouldChunk(1_000_000)).toBe(true);
  expect(partSizeFor(1_000_000)).toBe(500_000);
  expect(partSizeFor(5_000_000)).toBe(1_666_667);
  expect(partSizeFor(8_000_000)).toBe(2_000_000);
  for (const size of [1_000_001, 4_000_001, 7_000_009, 8_000_000]) {
    const part = partSizeFor(size);
    const count = Math.ceil(size / part);
    expect(count).toBeGreaterThanOrEqual(2);
    expect(count).toBeLessThanOrEqual(4);
    expect(count * part - size).toBeLessThan(count);
  }
  expect(partSizeFor(8_000_001)).toBe(2 * 1024 ** 2);
  expect(partSizeFor(20_000_000)).toBe(4 * 1024 ** 2);
  expect(partSizeFor(200_000_000)).toBe(chunkSize);
  expect(partSizeFor(1_000_000_000)).toBe(16 * 1024 ** 2);
  vi.stubGlobal('crypto', {});
  expect(shouldChunk(8_000_000)).toBe(false);
  expect(shouldChunk(32 * 1024 ** 2)).toBe(true);
});

function harness() {
  const scheduler = new UploadScheduler();
  const owner = {};
  const tasks: Promise<void>[] = [];
  const active = new Map<number, {
    report: (bytes: number) => void;
    done: () => void;
    fail: (cause: unknown) => void;
  }>();
  const started: number[] = [];
  let time = 0;
  vi.spyOn(performance, 'now').mockImplementation(() => time);
  const add = (file = owner, signal = new AbortController().signal) => {
    const index = tasks.length;
    const task = scheduler.send(file, signal, (report) => new Promise<void>((resolve, reject) => {
      started.push(index);
      active.set(index, {
        report,
        done: () => { active.delete(index); resolve(); },
        fail: (e) => { active.delete(index); reject(e); },
      });
    }));
    tasks.push(task);
    return task;
  };
  const tick = async (ms = 0) => {
    time += ms;
    await Promise.resolve();
    await Promise.resolve();
  };
  const finish = async () => {
    for (let i = 0; i <= tasks.length; i++) {
      await tick();
      if (!active.size) break;
      for (const item of [...active.values()]) item.done();
    }
    await Promise.allSettled(tasks);
  };
  return { add, tick, finish, active, started };
}

it('increases only while aggregate speed grows, upper-bounds active requests and resets after idle', async () => {
  const h = harness();
  for (let i = 0; i < 13; i++) h.add();
  await h.tick();
  expect(h.active.size).toBe(2);
  let sent = 0;
  for (let i = 0; i < 8; i++) {
    await h.tick(1000);
    sent += (i + 2) * 100_000;
    h.active.get(0)!.report(sent);
    await h.tick();
    expect(h.active.size).toBe(Math.min(3 + i, maxParallelParts));
  }
  await h.finish();
  expect(h.started).toHaveLength(13);
  for (let i = 0; i < 4; i++) h.add();
  await h.tick();
  expect(h.active.size).toBe(2);
  await h.finish();
});

it('withdraws an unhelpful probe without aborting active requests or counting repeated progress', async () => {
  const h = harness();
  for (let i = 0; i < 6; i++) h.add();
  await h.tick(1000);
  h.active.get(0)!.report(100_000);
  await h.tick();
  expect(h.active.size).toBe(3);
  await h.tick(250);
  h.active.get(0)!.report(100_000);
  await h.tick(750);
  h.active.get(1)!.report(100_000);
  expect(h.active.size).toBe(3);
  h.active.get(0)!.done();
  await h.tick();
  expect(h.active.size).toBe(2);
  await h.tick(1000);
  h.active.get(2)!.report(500_000);
  expect(h.started).toEqual([0, 1, 2]);
  await h.finish();
});

it('gives another book the next free slot, removes cancelled waiters and backs off on errors', async () => {
  const h = harness();
  const cancel = new AbortController();
  const job = {};
  h.add();
  h.add();
  h.add();
  const cancelled = h.add(job, cancel.signal);
  h.add(job);
  h.add();
  await h.tick();
  cancel.abort();
  await expect(cancelled).rejects.toMatchObject({ name: 'AbortError' });
  await h.tick(1000);
  h.active.get(0)!.report(100_000);
  await h.tick();
  expect(h.started).toEqual([0, 1, 4]);
  h.active.get(4)!.fail(new Error('interrupted'));
  await h.tick();
  expect(h.active.size).toBe(2);
  await h.finish();
  expect(h.started).toEqual([0, 1, 4, 2, 5]);
});

it('probes on acknowledgement when a proxy buffers all bytes at the start', async () => {
  const h = harness();
  for (let i = 0; i < 5; i++) h.add();
  await h.tick(10);
  h.active.get(0)!.report(2_000_000);
  h.active.get(1)!.report(2_000_000);
  await h.tick(9990);
  h.active.get(0)!.done();
  await h.tick();
  expect(h.active.size).toBe(3);
  await h.finish();
});

it('shows only recent bytes, clears stale estimates and formats slower connections in KB/s', () => {
  const rate = new TransferRate();
  expect(rate.update(0, 0)).toBe(0);
  expect(rate.update(200_000, 1000)).toBe(200_000);
  expect(rate.update(0, 2000)).toBe(100_000);
  expect(rate.update(0, 6000)).toBe(0);
  expect(rate.update(100_000, 6500)).toBe(200_000);
  rate.reset();
  expect(rate.update(0, 8000)).toBe(0);
  expect(uploadEstimate(8_000_000, 0.2)).toBe('200 KB/s · 还需约 40 秒');
  expect(uploadEstimate(200_000_000, 2.5)).toBe('2.50 MB/s · 还需约 2 分钟');
  expect(uploadEstimate(1_000_000_000, 0.2)).toContain('1 小时 23 分钟');
  expect(uploadEstimate(8_000_000, 0)).toBe('');
  expect(uploadEstimate(0, 2.5)).toBe('');
});
