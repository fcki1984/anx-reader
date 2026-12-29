import { afterEach, expect, it, vi } from 'vitest';
import { requestJson } from '../api/client';
import { cloudState, isCloudBound } from '../api/cloudState';
import { cloudAvailable, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import { closeWebState, openWebState, refreshWebState } from '../api/webStateApi';

vi.mock('../api/client', () => ({ requestJson: vi.fn() }));
const send = vi.mocked(requestJson);
const id = { libraryId: 'my-books', generation: 'new', deviceId: 'A' };
const key = (name: string) => JSON.stringify([name, id.libraryId, id.generation]);
const first = (entries = {}) => ({ full: true, revision: 1, entries });
const patch = (i: number) => JSON.parse(send.mock.calls[i][1]!.body as string).updates;

afterEach(() => {
  closeWebState();
  resumeCloud();
  send.mockReset();
});

it('refuses an incomplete first read instead of sending empty preferences', async () => {
  send.mockResolvedValueOnce({ revision: 1, full: false, entries: {} });
  await expect(openWebState(id)).rejects.toThrow();
  expect(isCloudBound()).toBe(false);
  expect(send).toHaveBeenCalledTimes(1);
});

it('coalesces an interaction, excludes other libraries, and can finish a small edit when leaving', async () => {
  const name = 'draft.thought:1-2-3-4';
  const scoped = key('draft.thought') + ':1-2-3-4';
  send.mockResolvedValueOnce(first({ [name]: 'old' }))
    .mockResolvedValueOnce({ baseRevision: 1, revision: 2, entries: { [name]: 'new' } });
  await openWebState(id);
  expect(cloudState.getItem(scoped)).toBe('old');
  cloudState.setItem(scoped, 'typing');
  cloudState.setItem(scoped, 'new');
  cloudState.setItem(JSON.stringify(['draft.thought', 'other', id.generation]), 'skip');
  await cloudState.flush();
  expect(patch(1)).toEqual([{ key: name, previous: 'old', value: 'new' }]);
  expect(send.mock.calls[1][1]?.keepalive).toBe(true);
  await refreshWebState(2);
  expect(send).toHaveBeenCalledTimes(2);
});

it('counts UTF-8 bytes before using keepalive and removes drafts missing in a fresh snapshot', async () => {
  const large = '长'.repeat(20000);
  send.mockResolvedValueOnce(first())
    .mockResolvedValueOnce({ baseRevision: 1, revision: 2, entries: { note: large } })
    .mockResolvedValueOnce({ revision: 3, full: true, entries: {} });
  await openWebState(id);
  cloudState.setItem(key('note'), large);
  await cloudState.flush();
  expect(send.mock.calls[1][1]?.keepalive).toBe(false);
  await refreshWebState(3);
  expect(cloudState.getItem(key('note'))).toBeNull();
});

it('reads intervening remote changes even when our own PATCH has a later revision', async () => {
  send.mockResolvedValueOnce(first({ mode: 'old' }))
    .mockResolvedValueOnce({ baseRevision: 2, revision: 3, entries: { mode: 'new' } })
    .mockResolvedValueOnce({ full: false, revision: 3, entries: { mode: 'new', display: 'wide' } });
  await openWebState(id);
  cloudState.setItem(key('mode'), 'new');
  await cloudState.flush();
  await refreshWebState(3);
  expect(send.mock.calls[2][0]).toBe('/api/web/state?since=1');
  expect(cloudState.getItem(key('display'))).toBe('wide');
});

it('a failed save stops later edits and reconnect reads the server without a retry', async () => {
  send.mockResolvedValueOnce(first()).mockRejectedValueOnce(Error('lost receipt'))
    .mockResolvedValueOnce(first({ display: 'saved on B' }));
  await openWebState(id);
  cloudState.setItem(key('display'), 'first');
  await expect(cloudState.flush()).rejects.toThrow();
  expect(cloudAvailable()).toBe(false);
  cloudState.setItem(key('display'), 'offline');
  closeWebState();
  resumeCloud();
  await openWebState(id);
  await cloudState.flush();
  expect(cloudState.getItem(key('display'))).toBe('saved on B');
  expect(send.mock.calls.map(([, options]) => options?.method ?? 'GET')).toEqual(['GET', 'PATCH', 'GET']);
});

it('ignores a delayed save from a previous visit after another device updated the library', async () => {
  let reply!: (result: unknown) => void;
  send.mockResolvedValueOnce(first())
    .mockImplementationOnce(() => new Promise((resolve) => { reply = resolve; }))
    .mockResolvedValueOnce(first({ display: 'B' }));
  await openWebState(id);
  cloudState.setItem(key('display'), 'A');
  await Promise.resolve();
  reportConnectionLoss();
  closeWebState();
  resumeCloud();
  await openWebState(id);
  reply({ baseRevision: 1, revision: 2, entries: { display: 'late' } });
  await Promise.resolve();
  await Promise.resolve();
  expect(cloudState.getItem(key('display'))).toBe('B');
  expect(send).toHaveBeenCalledTimes(3);
});
