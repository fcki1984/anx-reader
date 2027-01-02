import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { DatabaseBackups } from '../components/DatabaseBackups';
import { CloudLogs } from '../components/CloudLogs';
import { api } from '../api/client';
import type { BackupList, BackupPlan, LogReport } from '../api/cloudMaintenance';

const manual = { enabled: false, time: '03:00', utcOffsetMinutes: 0, maxCount: 7, revision: 0 };
const files = [
  { type: 'scheduled' as const, fileName: 'time.db', sizeBytes: 512, createdAtMs: 1711111111111 },
  { type: 'manual' as const, fileName: 'hand.db', sizeBytes: 4096, createdAtMs: 1711111111100 },
  { type: 'legacy' as const, fileName: '备份 01.db', sizeBytes: 3 * 1024 ** 2, createdAtMs: 1711111111000 },
];
const calls: { url: string; method: string; body: unknown; device: string | null }[] = [];
let data: BackupList;
let logs: LogReport;
let fail: { status: number; error: string } | undefined;
let root: ReturnType<typeof createRoot>, el: HTMLElement, client: QueryClient;
const find = (label: string) =>
  [...el.querySelectorAll('button')].find((b) => (b.getAttribute('aria-label') || b.textContent) === label)!;
const tick = () =>
  act(async () => {
    await vi.advanceTimersByTimeAsync(30);
  });
async function click(button: HTMLElement | string) {
  await act(async () => (typeof button === 'string' ? find(button) : button).click());
  await tick();
}
async function value(name: string, text: string) {
  const input = el.querySelector<HTMLInputElement>('[aria-label="' + name + '"]')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, text);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
}
async function mount(view: React.ReactNode) {
  await act(async () => root.render(<QueryClientProvider client={client}>{view}</QueryClientProvider>));
  await tick();
}
const toggle = () => el.querySelector<HTMLInputElement>('[type=checkbox]')!;
beforeEach(async () => {
  vi.useFakeTimers();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
  client = new QueryClient();
  data = { schedule: { ...manual }, backups: [...files] };
  logs = {
    enabled: true,
    limit: 300,
    total: 2,
    capacityMb: 10,
    level: 'INFO',
    sizeBytes: 120,
    activeBytes: 120,
    segments: 1,
    entries: [
      {
        id: 2,
        level: 'ERROR',
        atMs: 1711234567000,
        category: 'model',
        status: 'error',
        durationMs: 310,
        httpStatus: 429,
        code: 'rate_limited',
        message: '稍后重试',
      },
      { id: 1, level: 'INFO', atMs: 1711234560000, category: 'backup', status: 'ok', durationMs: 42 },
    ],
  };
  calls.length = 0;
  fail = undefined;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (url === '/api/auth/me')
      return Response.json({ deviceId: 'web-test', libraryId: 'lib', generation: 'one' });
    const body = init.body && JSON.parse(String(init.body));
    const method = init.method!;
    calls.push({ url, method, body, device: new Headers(init.headers).get('X-Anx-Device') });
    if (fail) {
      const current = fail;
      fail = undefined;
      return Response.json(current, { status: current.status });
    }
    if (url === '/api/admin/logs?since=1.2.INFO.10') return Response.json({ unchanged: true });
    if (url === '/api/admin/logs?trace=AI-abcdef0123456789') {
      return Response.json({ ...logs, entries: logs.entries.slice().reverse() });
    }
    if (url === '/api/admin/logs?before=1.99') {
      return Response.json({
        ...logs,
        nextBefore: undefined,
        entries: [{ ...logs.entries[1], id: 0, durationMs: 808 }],
      });
    }
    if (url === '/api/admin/logs') {
      if (method === 'PATCH') {
        Object.assign(logs, body);
        logs.enabled = logs.level !== 'OFF';
      }
      if (method === 'DELETE') {
        logs.entries = [];
        logs.total = logs.sizeBytes = logs.activeBytes = logs.segments = 0;
        delete logs.nextBefore;
      }
      return Response.json(logs);
    }
    if (url === '/api/admin/backups') return Response.json(data);
    if (url === '/api/admin/backups/schedule') {
      const plan: BackupPlan = body;
      data.schedule = { ...plan, revision: plan.revision + 1, nextRunMs: Date.now() + 86400000 };
      return Response.json(data.schedule);
    }
    if (url === '/api/admin/backup') {
      const newFile = { ...files[1], fileName: 'new.db' };
      data.backups.unshift(newFile);
      return Response.json({ ...newFile, ok: true, latestSeq: 15 });
    }
    if (method === 'DELETE') {
      data.backups = data.backups.filter(
        (file) => encodeURIComponent(file.fileName) !== url.split('/').at(-1),
      );
      return Response.json({ ok: true });
    }
    throw Error('unexpected path');
  });
  await api.me();
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  el.remove();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('lists all generations, creates immediately, confirms just one deletion and reloads the list', async () => {
  await mount(<DatabaseBackups />);
  expect(calls[0]).toMatchObject({ device: 'web-test', url: '/api/admin/backups' });
  expect(el.textContent).toContain('旧版热备份 · 3.0 MiB');
  expect(el.textContent).toContain('手动备份 · 4.0 KiB');
  expect(el.textContent).toContain('定时备份 · 512 B');
  expect(el.textContent).toContain(new Date(files[0].createdAtMs).toLocaleString());
  await click('立即备份数据库');
  expect(el.querySelectorAll('li')).toHaveLength(4);
  expect(el.querySelector('li')!.textContent).toContain('new.db');
  const confirm = vi.fn().mockReturnValueOnce(false).mockReturnValueOnce(true);
  vi.stubGlobal('confirm', confirm);
  await click('删除备份 备份 01.db');
  expect(confirm).toHaveBeenCalledWith(expect.stringContaining('备份 01.db'));
  expect(calls.some((c) => c.method === 'DELETE')).toBe(false);
  await click('删除备份 备份 01.db');
  expect(calls.filter((c) => c.method === 'DELETE')).toEqual([
    expect.objectContaining({
      url: '/api/admin/backups/' + encodeURIComponent('备份 01.db'),
      device: 'web-test',
    }),
  ]);
  expect(el.querySelectorAll('li')).toHaveLength(3);
  expect(el.querySelector('ul')!.textContent).not.toContain('备份 01.db');
});

it('validates daily schedule, saves the local offset on first use and disables without deleting files', async () => {
  await mount(<DatabaseBackups />);
  expect(toggle().checked).toBe(false);
  await click(toggle());
  await value('每日备份时间', '05:40');
  for (const bad of ['', '0', '1.5', '-2']) {
    await value('最大定时备份数量', bad);
    expect(find('保存定时设置').disabled).toBe(true);
  }
  await value('最大定时备份数量', '730');
  expect(find('保存定时设置').disabled).toBe(false);
  await value('最大定时备份数量', '2');
  await click('保存定时设置');
  expect(calls.at(-1)).toMatchObject({
    method: 'PUT',
    device: 'web-test',
    url: '/api/admin/backups/schedule',
    body: {
      ...manual,
      enabled: true,
      time: '05:40',
      utcOffsetMinutes: -new Date().getTimezoneOffset() || 0,
      maxCount: 2,
    },
  });
  expect(el.textContent).toContain('下次备份');
  expect(el.textContent).toContain('保留手动和旧版备份');
  await click(toggle());
  await click('保存定时设置');
  expect(calls.at(-1)?.body).toMatchObject({ enabled: false, maxCount: 2, revision: 1 });
  expect(data.backups).toEqual(files);
});

it('preserves the saved offset, protects a concurrent edit and recovers after a refresh failure', async () => {
  fail = { status: 500, error: 'backup_failed' };
  await mount(<DatabaseBackups />);
  expect(el.textContent).toContain('无法读取最新备份');
  data.schedule = {
    ...manual,
    enabled: true,
    revision: 3,
    utcOffsetMinutes: -210,
    last: { state: 'interrupted', atMs: Date.now() },
  };
  await click('刷新备份列表');
  expect(el.textContent).toContain('UTC−03:30');
  expect(el.textContent).toContain('已中断');
  await value('最大定时备份数量', '5');
  data.schedule = { ...data.schedule, maxCount: 11, revision: 4 };
  fail = { status: 409, error: 'schedule_changed' };
  await click('保存定时设置');
  expect(calls.find((c) => c.method === 'PUT')?.body).toEqual({
    ...manual,
    enabled: true,
    revision: 3,
    utcOffsetMinutes: -210,
    maxCount: 5,
  });
  expect(el.textContent).toContain('另一端已修改');
  expect(find('保存定时设置').disabled).toBe(true);
  await click('使用最新设置');
  expect(el.querySelector<HTMLInputElement>('[type=number]')!.value).toBe('11');
});

const level = () => el.querySelector<HTMLSelectElement>('[aria-label="记录级别"]')!;
async function changeLevel(next: string) {
  await act(async () => {
    level().value = next;
    level().dispatchEvent(new Event('change', { bubbles: true }));
  });
  await tick();
}
async function capacity(next: string) {
  await value('总容量（MB）', next);
  await act(async () => {
    el.querySelector('input')!.dispatchEvent(new Event('focusout', { bubbles: true }));
  });
  await tick();
}

it('uses one level for recording and viewing and clears hidden history only after confirmation', async () => {
  await mount(<CloudLogs />);
  expect(el.textContent).toContain('模型 · 失败');
  expect(el.textContent).toContain('记录和显示 INFO、WARNING、ERROR');
  expect(el.textContent).not.toContain('稍后重试');
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  expect(el.textContent).toContain('310 ms');
  expect(el.textContent).toContain('rate_limited · 稍后重试');
  expect(el.textContent).toContain('每段 1 MB');
  expect(el.querySelectorAll('select')).toHaveLength(1);
  expect([...level().options].map((option) => option.value)).toEqual([
    'DEBUG',
    'INFO',
    'WARNING',
    'ERROR',
    'OFF',
  ]);
  await changeLevel('OFF');
  expect(calls.at(-1)).toMatchObject({ method: 'PATCH', body: { level: 'OFF' }, device: 'web-test' });
  await click('刷新日志');
  expect(level().value).toBe('OFF');
  expect(el.textContent).toContain('已停止写入，仍可查看全部历史日志');
  expect(el.querySelectorAll('li')).toHaveLength(2);
  await click('清空日志');
  expect(el.textContent).toContain('当前级别下未显示的记录');
  await click('取消');
  expect(calls.some((c) => c.method === 'DELETE')).toBe(false);
  await click('清空日志');
  await click('确认清空');
  expect(calls.at(-1)).toMatchObject({
    method: 'DELETE',
    url: '/api/admin/logs',
    body: { confirm: true },
    device: 'web-test',
  });
  expect(find('清空日志').disabled).toBe(true);
  expect(level().value).toBe('OFF');
  expect(el.textContent).toContain('已清空运行日志');
  await changeLevel('DEBUG');
  expect(logs.enabled).toBe(true);
  expect(el.textContent).toContain('记录和显示 DEBUG、INFO、WARNING、ERROR');
});

it('can clear records hidden by ERROR, validates capacity and confirms removing older segments', async () => {
  logs = { ...logs, entries: [], segments: 3, sizeBytes: 2300000, activeBytes: 202848, level: 'ERROR' };
  await mount(<CloudLogs />);
  expect(el.textContent).toContain('当前级别下暂无记录');
  expect(find('清空日志').disabled).toBe(false);
  for (const bad of ['', '0', '-1', '1.5']) {
    await capacity(bad);
    expect(el.textContent).toContain('请输入至少 1 MB');
  }
  await capacity('2');
  expect(el.textContent).toContain('移除最早的 1 段');
  await click('取消');
  expect(calls).toHaveLength(1);
  await capacity('1');
  await click('确认调整');
  expect(calls.at(-1)).toMatchObject({ method: 'PATCH', body: { capacityMb: 1 } });
  await capacity('20');
  expect(calls.at(-1)).toMatchObject({ method: 'PATCH', body: { capacityMb: 20 } });
  await click('清空日志');
  await click('确认清空');
  expect(logs.total).toBe(0);
});

it('reuses unchanged pages, opens one chronological trace and returns to the journal', async () => {
  logs.revision = '1.2';
  logs.nextBefore = '1.99';
  for (const entry of logs.entries) {
    entry.trace = 'AI-abcdef0123456789';
    entry.related = true;
  }
  await mount(<CloudLogs />);
  await click('刷新日志');
  expect(calls.at(-1)?.url).toBe('/api/admin/logs?since=1.2.INFO.10');
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  await click('同一轮会话记录');
  expect(calls.at(-1)?.url).toBe('/api/admin/logs?trace=AI-abcdef0123456789');
  expect(el.querySelector('li')!.textContent).toContain('备份');
  await click('返回日志');
  expect(el.querySelector('li')!.textContent).toContain('模型');
  expect(el.textContent).toContain('310 ms');
  await click('更早日志');
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  await click('同一轮会话记录');
  await click('返回日志');
  expect(el.textContent).toContain('808 ms');
  expect(calls.at(-1)?.url).toBe('/api/admin/logs?before=1.99');
});

it('never reports failed writes as successful and allows another read after a permissions error', async () => {
  fail = { status: 403, error: 'web_only' };
  await mount(<CloudLogs />);
  expect(el.textContent).toContain('请使用登录当前云库的网页');
  await click('刷新日志');
  fail = { status: 503, error: 'log_unavailable' };
  await changeLevel('OFF');
  expect(el.textContent).toContain('操作未确认');
  expect(level().value).toBe('INFO');
  expect(el.querySelectorAll('li')).toHaveLength(2);
});

it('recovers after a missing backup and never removes anything else on failure', async () => {
  await mount(<DatabaseBackups />);
  vi.stubGlobal('confirm', () => true);
  data.backups = data.backups.filter((file) => file.fileName !== 'hand.db');
  fail = { status: 404, error: 'backup_missing' };
  await click('删除备份 hand.db');
  expect(el.textContent).toContain('这份备份已不存在');
  expect(el.querySelectorAll('li')).toHaveLength(2);
  expect(el.querySelector('ul')!.textContent).not.toContain('hand.db');
  expect(find('删除备份 备份 01.db')).toBeDefined();
  fail = { status: 409, error: 'backup_busy' };
  await click('立即备份数据库');
  expect(el.textContent).toContain('服务器正在备份');
  expect(el.querySelectorAll('li')).toHaveLength(2);
});

it('refreshes after a running schedule finishes and lists the new file without dropping a draft', async () => {
  data.schedule = { ...manual, revision: 1, enabled: true, last: { state: 'running', atMs: Date.now() } };
  await mount(<DatabaseBackups />);
  expect(find('立即备份数据库').disabled).toBe(true);
  await value('最大定时备份数量', '15');
  data.schedule.last = { state: 'success', atMs: Date.now() };
  data.backups.unshift({ ...files[0], fileName: 'today.db' });
  await act(async () => {
    await vi.advanceTimersByTimeAsync(3050);
  });
  expect(el.textContent).toContain('today.db');
  expect(find('立即备份数据库').disabled).toBe(false);
  expect(el.querySelector<HTMLInputElement>('[type=number]')!.value).toBe('15');
  expect(find('保存定时设置').disabled).toBe(false);
});

it('shows a pending backup and its retry separately from the next regular run', async () => {
  data.schedule = {
    ...manual,
    enabled: true,
    revision: 1,
    dueAtMs: 10000,
    nextRunMs: Date.now() + 60000,
    last: { state: 'busy', atMs: Date.now() },
  };
  await mount(<DatabaseBackups />);
  expect(el.textContent).toContain('待补做 · 下次尝试');
  expect(el.textContent).toContain('等待其他备份');
  expect(calls.every((c) => c.method === 'GET')).toBe(true);
});

it('navigates older log pages and clears from an older page only after confirmation', async () => {
  logs = { ...logs, total: 303, sizeBytes: 1048576, nextBefore: '1.99' };
  await mount(<CloudLogs />);
  expect(el.textContent).toContain('共 303 条');
  expect(el.textContent).toContain('1.00 / 10 MB');
  await click('更早日志');
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  expect(el.textContent).toContain('808 ms');
  expect(calls.at(-1)?.device).toBe('web-test');
  await click('较新日志');
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  expect(el.textContent).toContain('310 ms');
  await click('更早日志');
  await click('清空日志');
  await click('确认清空');
  expect(el.textContent).toContain('已清空运行日志');
  expect(el.textContent).not.toContain('808 ms');
});

it('allows turning off a running schedule without requesting another backup', async () => {
  data.schedule = { ...manual, enabled: true, revision: 1, last: { state: 'running', atMs: Date.now() } };
  await mount(<DatabaseBackups />);
  await click(toggle());
  await click('保存定时设置');
  expect(calls.filter((c) => c.method !== 'GET')).toEqual([
    expect.objectContaining({
      method: 'PUT',
      body: expect.objectContaining({ enabled: false, revision: 1 }),
    }),
  ]);
  expect(el.textContent).toContain('当前仅手动备份');
});

it('refreshes current logs while enabled, holds older pages still and hides a deleted page', async () => {
  logs = { ...logs, total: 303, sizeBytes: 1048576, nextBefore: '1.99' };
  await mount(<CloudLogs />);
  const advance = async () =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(5100);
    });
  logs.total = 304;
  await advance();
  expect(el.textContent).toContain('共 304 条');
  await click('更早日志');
  const pages = calls.length;
  await advance();
  expect(calls).toHaveLength(pages);
  await click(el.querySelector<HTMLButtonElement>('.log-event')!);
  expect(el.textContent).toContain('808 ms');
  fail = { status: 409, error: 'logs_changed' };
  await act(async () => {
    await client.invalidateQueries({ queryKey: ['cloudLogs'] });
  });
  await tick();
  expect(el.textContent).not.toContain('808 ms');
  await click('刷新日志');
  expect(el.textContent).toContain('共 304 条');
  await changeLevel('OFF');
  const stopped = calls.length;
  await advance();
  expect(calls).toHaveLength(stopped);
});
