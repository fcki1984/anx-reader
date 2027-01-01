import { afterEach, expect, it, vi } from 'vitest';
import { requestJson } from '../api/client';
import { cloudState, hasPendingSaves, isCloudBound, saveIssues, type StateEdit } from '../api/cloudState';
import { cloudAvailable, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import { closeWebState, openWebState, refreshWebState, reviewSave } from '../api/webStateApi';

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
  await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  expect(saveIssues()).toMatchObject([{ value: 'first', cloud: 'saved on B', reason: 'conflict' }]);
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

const draft = 'draft.["annotation","book"]';
const changes = (init?: RequestInit): StateEdit[] => JSON.parse(String(init?.body)).updates;
const accepted = (updates: StateEdit[], baseRevision = 1) => ({
  baseRevision, revision: baseRevision + 1,
  entries: Object.fromEntries(updates.map(({ key, value }) => [key, value])),
});
const refused = { status: 413, code: 'request_failed' };
const methods = () => send.mock.calls.map(([, options]) => options?.method ?? 'GET');

it('splits by actual UTF-8 bytes including escaped original text and sends a larger single draft intact', async () => {
  const prior = '长'.repeat(1_000_000);
  const expanded = '\n\t"\\'.repeat(140_000);
  const huge = '🌱合成'.repeat(900_000) + '末字';
  const sizes: number[] = [];
  let revision = 1;
  send.mockResolvedValueOnce(first({ [draft]: prior })).mockImplementation(async (_, init) => {
    sizes.push(new TextEncoder().encode(String(init?.body)).byteLength);
    return accepted(changes(init), revision++);
  });
  await openWebState(id);
  cloudState.setItem(key(draft), expanded);
  cloudState.setItem(key('draft.b'), prior);
  cloudState.setItem(key('draft.c'), prior);
  cloudState.setItem(key('draft.d'), huge);
  for (let i = 0; i < 65; i++) cloudState.setItem(key('bookChapter.' + i), String(i));
  await cloudState.flush();
  expect(sizes).toHaveLength(5);
  expect([1, 2, 3, 4, 5].map((n) => patch(n).length)).toEqual([2, 1, 1, 64, 1]);
  expect(sizes.filter((n) => n > 8 * 1024 ** 2)).toEqual([sizes[2]]);
  expect(patch(3)[0].value).toBe(huge);
  expect(send.mock.calls[3][1]?.keepalive).toBe(false);
  expect(cloudState.getItem(key(draft))).toBe(expanded);
  expect(hasPendingSaves()).toBe(false);
});

it.each([refused, { status: 400, code: 'invalid_web_state' }, { status: 409, code: 'web_state_changed' }])(
  'isolates a definitive rejection %j, keeps unrelated edits moving and refreshes without pausing', async (failure) => {
    const saved: string[] = [];
    let revision = 1;
    send.mockResolvedValueOnce(first()).mockImplementation(async (_, init) => {
      if (!init?.method) return { full: false, revision: ++revision, entries: { remote: 'another tab' } };
      const edits = changes(init);
      if (edits.some((e) => e.key === draft)) throw failure;
      saved.push(...edits.map((e) => e.key));
      return accepted(edits, revision++);
    });
    await openWebState(id);
    cloudState.setItem(key('a'), 'ok');
    cloudState.setItem(key(draft), '保留末字');
    for (let i = 0; i < 70; i++) cloudState.setItem(key('b' + i), 'safe');
    await expect(cloudState.flush()).rejects.toThrow('未确认保存');
    expect(cloudAvailable()).toBe(true);
    expect(saveIssues()).toMatchObject([{ key: draft, previous: null, value: '保留末字' }]);
    expect(cloudState.getItem(key(draft))).toBe('保留末字');
    expect(saved).toEqual(['a', ...Array.from({ length: 70 }, (_, i) => 'b' + i)]);
    const count = send.mock.calls.length;
    await expect(cloudState.flush()).rejects.toThrow('未确认保存');
    expect(send).toHaveBeenCalledTimes(count);
    cloudState.setItem(key('later'), 'new');
    await refreshWebState();
    expect(saved.at(-1)).toBe('later');
    expect(cloudState.getItem(key('remote'))).toBe('another tab');
    expect(cloudAvailable()).toBe(true);
    expect(hasPendingSaves()).toBe(true);
    const leave = new Event('beforeunload', { cancelable: true });
    window.dispatchEvent(leave);
    expect(leave.defaultPrevented).toBe(true);
  },
);

it('checks an ambiguous response against the server before retry and never trusts extra receipt keys', async () => {
  send.mockResolvedValueOnce(first())
    .mockResolvedValueOnce({ revision: 2, baseRevision: 1, entries: { [draft]: '字', 'tool-defaults-v1': 'grant' } })
    .mockResolvedValueOnce({ ...first({ [draft]: '字' }), revision: 2 });
  await openWebState(id);
  cloudState.setItem(key(draft), '字');
  await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  expect(cloudState.getItem(key('tool-defaults-v1'))).toBeNull();
  expect(cloudAvailable()).toBe(true);
  expect(methods()).toEqual(['GET', 'PATCH']);
  await reviewSave(saveIssues()[0], true);
  expect(methods()).toEqual(['GET', 'PATCH', 'GET']);
  expect(hasPendingSaves()).toBe(false);
  await cloudState.flush();
});

it('does not split or replay a partially acknowledged batch, or advance past its missing receipt', async () => {
  send.mockResolvedValueOnce(first())
    .mockResolvedValueOnce({ revision: 2, baseRevision: 1, entries: { a: 'A' } })
    .mockResolvedValueOnce({ full: false, revision: 2, entries: { a: 'A', [draft]: '原文' } });
  await openWebState(id);
  cloudState.setItem(key('a'), 'A');
  cloudState.setItem(key(draft), '原文');
  await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  expect(saveIssues()).toHaveLength(2);
  expect(methods()).toEqual(['GET', 'PATCH']);
  await refreshWebState(2);
  expect(send.mock.calls[2][0]).toBe('/api/web/state?since=1');
  expect(saveIssues()).toHaveLength(0);
  expect(cloudState.getItem(key('a'))).toBe('A');
  await cloudState.flush();
});

it('keeps new typing during a rejection and retries only after checking the original base', async () => {
  let refuse!: (reason: unknown) => void;
  send.mockResolvedValueOnce(first({ [draft]: '原稿' }))
    .mockImplementationOnce(() => new Promise((_, reject) => { refuse = reject; }))
    .mockResolvedValueOnce(first({ [draft]: '原稿' }))
    .mockImplementationOnce(async (_, init) => accepted(changes(init)));
  await openWebState(id);
  cloudState.setItem(key(draft), '第一稿');
  await Promise.resolve();
  cloudState.setItem(key(draft), '第二稿');
  refuse(refused);
  await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  expect(saveIssues()).toMatchObject([{ previous: '原稿', value: '第二稿' }]);
  await reviewSave(saveIssues()[0], true);
  await cloudState.flush();
  expect(patch(3)).toEqual([{ key: draft, previous: '原稿', value: '第二稿', strict: true }]);
  expect(saveIssues()).toHaveLength(0);
  expect(cloudState.getItem(key(draft))).toBe('第二稿');
});

it('cannot replace a competing draft on retry or drop the local text on a refresh', async () => {
  send.mockResolvedValueOnce(first({ [draft]: '原稿' })).mockRejectedValueOnce(refused)
    .mockResolvedValueOnce({ ...first({ [draft]: '异地续写' }), revision: 2 })
    .mockResolvedValueOnce({ ...first({ [draft]: '异地续写' }), revision: 2 })
    .mockResolvedValueOnce({ ...first({ [draft]: '云端最终版' }), revision: 3 });
  await openWebState(id);
  cloudState.setItem(key(draft), '本页续写');
  await expect(cloudState.flush()).rejects.toThrow();
  await refreshWebState();
  expect(cloudState.getItem(key(draft))).toBe('本页续写');
  await reviewSave(saveIssues()[0], true);
  expect(saveIssues()).toMatchObject([{ reason: 'conflict', cloud: '异地续写', value: '本页续写' }]);
  await reviewSave(saveIssues()[0], false);
  expect(cloudState.getItem(key(draft))).toBe('云端最终版');
  expect(methods()).toEqual(['GET', 'PATCH', 'GET', 'GET', 'GET']);
  expect(hasPendingSaves()).toBe(false);
});

it.each(['旧稿', '首轮编辑', '后续编辑', '另一窗口'])(
  'reconnects only after reading %s and reconciles the newest edit without a blind replay', async (remote) => {
    let late!: (receipt: unknown) => void;
    send.mockResolvedValueOnce(first({ [draft]: '旧稿' }))
      .mockImplementationOnce(() => new Promise((resolve) => { late = resolve; }))
      .mockResolvedValueOnce({ ...first({ [draft]: remote }), revision: 2 })
      .mockImplementationOnce(async (_, init) => accepted(changes(init), 2));
    await openWebState(id);
    cloudState.setItem(key(draft), '首轮编辑');
    await Promise.resolve();
    cloudState.setItem(key(draft), '后续编辑');
    reportConnectionLoss();
    closeWebState();
    expect(hasPendingSaves()).toBe(true);
    expect(saveIssues()).toHaveLength(0);
    resumeCloud();
    await openWebState(id);
    await cloudState.flush(true);
    late({ revision: 2, baseRevision: 1, entries: { [draft]: '首轮编辑' } });
    await Promise.resolve();
    if (remote === '另一窗口') {
      expect(methods()).toEqual(['GET', 'PATCH', 'GET']);
      expect(saveIssues()).toMatchObject([{ reason: 'conflict', cloud: remote, value: '后续编辑' }]);
      expect(cloudState.getItem(key(draft))).toBe(remote);
    } else {
      expect(cloudState.getItem(key(draft))).toBe('后续编辑');
      expect(hasPendingSaves()).toBe(false);
      if (remote === '后续编辑') expect(methods()).toEqual(['GET', 'PATCH', 'GET']);
      else {
        expect(methods()).toEqual(['GET', 'PATCH', 'GET', 'PATCH']);
        expect(patch(3)).toEqual([{ key: draft, previous: remote, value: '后续编辑', strict: true }]);
      }
    }
  },
);

it.each([{ deviceId: 'B' }, { libraryId: 'new library' }, { generation: 'restored' }])(
  'does not reveal or resubmit interrupted or rejected drafts across %j', async (other) => {
    send.mockResolvedValueOnce(first()).mockRejectedValueOnce(refused).mockResolvedValueOnce(first());
    await openWebState(id);
    cloudState.setItem(key(draft), '此库私有');
    await expect(cloudState.flush()).rejects.toThrow();
    const old = saveIssues()[0];
    cloudState.setItem(key('another'), '未发出的新修改');
    reportConnectionLoss();
    closeWebState();
    resumeCloud();
    await openWebState({ ...id, ...other });
    await reviewSave(old, true);
    await cloudState.flush();
    expect(methods()).toEqual(['GET', 'PATCH', 'GET']);
    expect(saveIssues()).toHaveLength(0);
    expect(cloudState.keys()).toHaveLength(0);
    expect(hasPendingSaves()).toBe(false);
    expect(old.value).toBe('此库私有');
  },
);

it('keeps blocked settings out of active permissions and never auto-retries a refusal on reconnect', async () => {
  const name = 'tool-defaults-v1';
  send.mockResolvedValueOnce(first({ [name]: 'off' })).mockRejectedValueOnce(refused)
    .mockResolvedValueOnce(first({ [name]: 'off' }));
  await openWebState(id);
  cloudState.setItem(key(name), 'on');
  await expect(cloudState.flush()).rejects.toThrow();
  expect(cloudState.getItem(key(name))).toBe('off');
  reportConnectionLoss();
  closeWebState();
  resumeCloud();
  await openWebState(id);
  await cloudState.flush(true);
  expect(saveIssues()).toMatchObject([{ key: name, value: 'on', cloud: 'off' }]);
  expect(cloudState.getItem(key(name))).toBe('off');
  expect(methods()).toEqual(['GET', 'PATCH', 'GET']);
});

it('retains the only recovery copy through a failed reconnect and limits automatic recovery to one attempt', async () => {
  send.mockResolvedValueOnce(first()).mockRejectedValueOnce(Error('lost receipt'))
    .mockRejectedValueOnce(Error('still offline')).mockResolvedValueOnce(first())
    .mockRejectedValueOnce(Error('lost another receipt')).mockResolvedValueOnce(first());
  await openWebState(id);
  cloudState.setItem(key(draft), '需要恢复');
  await expect(cloudState.flush()).rejects.toThrow();
  closeWebState();
  resumeCloud();
  await expect(openWebState(id)).rejects.toThrow('still offline');
  closeWebState();
  expect(hasPendingSaves()).toBe(true);
  await openWebState(id);
  await expect(cloudState.flush()).rejects.toThrow();
  closeWebState();
  resumeCloud();
  await openWebState(id);
  expect(saveIssues()).toMatchObject([{ value: '需要恢复', reason: 'unconfirmed' }]);
  expect(methods()).toEqual(['GET', 'PATCH', 'GET', 'GET', 'PATCH', 'GET']);
});

it('does not falsely confirm a reverted setting while the first write has an unknown outcome', async () => {
  let reply!: (result: unknown) => void;
  send.mockResolvedValueOnce(first({ setting: 'before' }))
    .mockImplementationOnce(() => new Promise((resolve) => { reply = resolve; }))
    .mockResolvedValueOnce({ ...first({ setting: 'during' }), revision: 2 })
    .mockImplementationOnce(async (_, init) => accepted(changes(init), 2));
  await openWebState(id);
  cloudState.setItem(key('setting'), 'during');
  await Promise.resolve();
  cloudState.setItem(key('setting'), 'before');
  reply({ revision: 2, baseRevision: 1, entries: {} });
  await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  await reviewSave(saveIssues()[0], true);
  expect(patch(3)).toEqual([{ key: 'setting', value: 'before', previous: 'during', strict: true }]);
  expect(hasPendingSaves()).toBe(false);
});

it('a delayed review of an interrupted copy cannot replace a newer accepted edit after reconnect', async () => {
  let finishReview!: (result: unknown) => void;
  send.mockResolvedValueOnce(first({ [draft]: '原稿' })).mockRejectedValueOnce(Error('lost receipt'))
    .mockResolvedValueOnce(first({ [draft]: '异地续写' }))
    .mockImplementationOnce(() => new Promise((resolve) => { finishReview = resolve; }))
    // There is an unrelated intervening server revision, so the regular
    // snapshot cursor cannot advance on this receipt alone.
    .mockImplementationOnce(async (_, init) => accepted(changes(init), 2));
  await openWebState(id);
  cloudState.setItem(key(draft), '断线前的文字');
  await expect(cloudState.flush()).rejects.toThrow();
  closeWebState();
  resumeCloud();
  await openWebState(id);
  const review = reviewSave(saveIssues()[0], false);
  await Promise.resolve();
  cloudState.setItem(key(draft), '重新连接后新写的文字');
  await cloudState.flush(true);
  finishReview(first({ [draft]: '异地续写' }));
  await expect(review).rejects.toThrow('核对');
  expect(cloudState.getItem(key(draft))).toBe('重新连接后新写的文字');
  expect(saveIssues()).toMatchObject([{ value: '断线前的文字' }]);
});
