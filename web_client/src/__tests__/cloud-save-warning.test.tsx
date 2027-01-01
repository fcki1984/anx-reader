import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { cloudAvailable, resumeCloud } from '../api/cloudConnection';
import { cloudState, hasPendingSaves, saveIssues, type StateEdit } from '../api/cloudState';
import { closeWebState, openWebState } from '../api/webStateApi';
import { useCloudLibrary } from '../api/useCloudLibrary';
import { CloudSaveWarning } from '../components/CloudSaveWarning';

const identity = { libraryId: 'draft-test', generation: 'first', deviceId: 'device' };
const draft = 'draft.["annotation","book","anchor"]';
const key = () => libraryStorageKey(draft);
const saved = '云端原稿';
const prior = [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close];
let host: HTMLElement;
let root: ReturnType<typeof createRoot>;
let remote: string;
let refuse: boolean;
let requests: string[];
let qc: QueryClient;
const button = (text: string) => [...host.querySelectorAll('button')].find((b) => b.textContent === text)!;

let slow: boolean;
let transfers: Transfer[];
class Transfer {
  method = '';
  url = '';
  headers = new Headers();
  withCredentials = false;
  upload = { onprogress() {}, onload() {} };
  onprogress() {}
  onload() {}
  onabort() {}
  onloadend() {}
  status = 200;
  body?: string;
  response?: ArrayBuffer;
  open(method: string, url: string) { this.method = method; this.url = url; }
  setRequestHeader(key: string, value: string) { this.headers.set(key, value); }
  send(body?: string) {
    this.body = body;
    transfers.push(this);
    if (!slow) void this.complete();
  }
  async complete() {
    const response = await fetch(this.url, { method: this.method, body: this.body, headers: this.headers });
    this.status = response.status;
    this.response = await response.arrayBuffer();
    this.onload();
    this.onloadend();
  }
  abort() { this.onabort(); this.onloadend(); }
}

beforeEach(async () => {
  slow = false;
  transfers = [];
  vi.stubGlobal('XMLHttpRequest', Transfer);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = vi.fn();
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
  qc = new QueryClient();
  remote = saved;
  refuse = true;
  requests = [];
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/auth/me') return Response.json(identity);
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    expect(url).toBe('/api/web/state');
    const headers = new Headers(init?.headers);
    expect(headers.get('X-Anx-Library')).toBe(identity.libraryId);
    expect(headers.get('X-Anx-Generation')).toBe(identity.generation);
    expect(headers.get('X-Anx-Device')).toBe(identity.deviceId);
    requests.push(init?.method ?? 'GET');
    if (init?.method !== 'PATCH') return Response.json({ full: true, revision: 1, entries: { [draft]: remote } });
    if (refuse) return new Response('Request Entity Too Large', { status: 413 });
    const [edit]: StateEdit[] = JSON.parse(String(init.body)).updates;
    expect(edit.previous).toBe(remote);
    if (!slow) expect(edit.strict).toBe(true);
    remote = edit.value!;
    return Response.json({ baseRevision: 1, revision: 2, entries: { [draft]: remote } });
  }));
  await api.me();
});

afterEach(async () => {
  await act(async () => root.unmount());
  host.remove();
  qc.clear();
  resumeCloud();
  closeWebState();
  await api.logout();
  [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close] = prior;
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function rejectDraft() {
  await openWebState(identity);
  await act(async () => root.render(<CloudSaveWarning />));
  await act(async () => {
    cloudState.setItem(key(), '需要保留\n末字');
    await expect(cloudState.flush()).rejects.toThrow('未确认保存');
  });
  expect(cloudAvailable()).toBe(true);
  expect(host.querySelector('[role=alert]')!.textContent).toContain('1 项修改未确认保存');
  await act(async () => button('核对修改').click());
  const local = host.querySelector<HTMLTextAreaElement>('[aria-label="本页未保存的内容"]')!;
  expect(local.value).toBe('需要保留\n末字');
  expect(local.readOnly).toBe(true);
}

it('keeps a proxy-rejected draft visible and copyable until a verified retry succeeds', async () => {
  const write = vi.spyOn(Storage.prototype, 'setItem');
  await rejectDraft();
  const copy = vi.fn().mockResolvedValue(undefined);
  const old = Object.getOwnPropertyDescriptor(navigator, 'clipboard');
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: copy } });
  try {
    await act(async () => button('复制本页内容').click());
    expect(copy).toHaveBeenCalledWith('需要保留\n末字');
    expect(write).not.toHaveBeenCalled();
    refuse = false;
    await act(async () => button('核对并重试').click());
    expect(host.querySelector('[role=alert]')).toBeNull();
    expect(remote).toBe('需要保留\n末字');
    expect(requests).toEqual(['GET', 'PATCH', 'GET', 'PATCH']);
    expect(hasPendingSaves()).toBe(false);
  } finally {
    if (old) Object.defineProperty(navigator, 'clipboard', old);
    else Reflect.deleteProperty(navigator, 'clipboard');
  }
});

it('shows both versions after a conflict and discards only after an explicit choice', async () => {
  await rejectDraft();
  remote = '另一窗口的续写';
  await act(async () => button('核对并重试').click());
  expect(host.textContent).toContain('未覆盖云端');
  expect(host.querySelector<HTMLTextAreaElement>('[aria-label="云端版本"]')!.value).toBe(remote);
  vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
  await act(async () => button('放弃本页修改').click());
  expect(saveIssues()).toHaveLength(1);
  expect(cloudState.getItem(key())).toBe('需要保留\n末字');
  await act(async () => button('放弃本页修改').click());
  expect(host.textContent).toBe('');
  expect(cloudState.getItem(key())).toBe('另一窗口的续写');
  expect(requests).toEqual(['GET', 'PATCH', 'GET', 'GET']);
});

it('keeps the warning across a real hook unmount and reconnect without replaying a refusal', async () => {
  const recheck = vi.fn();
  function Page() {
    const { ready, paused } = useCloudLibrary(identity, recheck);
    return ready ? <CloudSaveWarning /> : <p>{paused || '连接中'}</p>;
  }
  await act(async () => root.render(<QueryClientProvider client={qc}><Page /></QueryClientProvider>));
  await act(async () => {
    cloudState.setItem(key(), '本页待处理');
    await cloudState.flush(true);
  });
  await act(async () => { window.dispatchEvent(new Event('offline')); });
  expect(host.textContent).toBe('网络已断开');
  expect(hasPendingSaves()).toBe(true);
  expect(cloudState.keys()).toHaveLength(0);
  await act(async () => { window.dispatchEvent(new Event('online')); });
  expect(recheck).toHaveBeenCalledOnce();
  expect(cloudState.getItem(key())).toBe(saved);
  expect(host.textContent).toContain('未确认保存');
  await act(async () => button('核对修改').click());
  expect(host.querySelector<HTMLTextAreaElement>('textarea')!.value).toBe('本页待处理');
  expect(requests).toEqual(['GET', 'PATCH', 'GET']);
});

it('renews the transfer timeout while a large snapshot or edit is making progress in either direction', async () => {
  vi.useFakeTimers();
  slow = true;
  refuse = false;
  const opening = openWebState(identity);
  const read = transfers[0];
  expect(read.withCredentials).toBe(true);
  expect(read.headers.get('Cache-Control')).toContain('no-store');
  await vi.advanceTimersByTimeAsync(12_000);
  read.onprogress();
  await vi.advanceTimersByTimeAsync(12_000);
  await read.complete();
  await opening;
  const large = '长'.repeat(20_000);
  cloudState.setItem(key(), large);
  const saving = cloudState.flush();
  await Promise.resolve();
  const write = transfers[1];
  expect(write.method).toBe('PATCH');
  expect(write.headers.get('X-Anx-Client')).toBe('web');
  expect(write.headers.get('Content-Type')).toBe('application/json');
  await vi.advanceTimersByTimeAsync(12_000);
  write.upload.onprogress();
  await vi.advanceTimersByTimeAsync(12_000);
  write.upload.onload();
  await vi.advanceTimersByTimeAsync(12_000);
  write.onprogress();
  await vi.advanceTimersByTimeAsync(12_000);
  await write.complete();
  await saving;
  expect(remote).toBe(large);
  expect(cloudAvailable()).toBe(true);
  expect(hasPendingSaves()).toBe(false);
  expect(vi.getTimerCount()).toBe(0);
});

it('cancels a stalled edit without dropping its text or pausing the whole library', async () => {
  await openWebState(identity);
  vi.useFakeTimers();
  slow = true;
  const large = '草稿'.repeat(10_000);
  cloudState.setItem(key(), large);
  const settlement = expect(cloudState.flush()).rejects.toThrow('未确认保存');
  await vi.advanceTimersByTimeAsync(15_001);
  await settlement;
  expect(saveIssues()).toMatchObject([{ value: large, reason: 'unconfirmed' }]);
  expect(cloudAvailable()).toBe(true);
  expect(vi.getTimerCount()).toBe(0);
});

it('aborts a cancelled snapshot and does not admit an old transfer', async () => {
  vi.useFakeTimers();
  slow = true;
  const controller = new AbortController();
  const opening = openWebState(identity, controller.signal);
  controller.abort();
  await expect(opening).rejects.toMatchObject({ name: 'AbortError' });
  expect(vi.getTimerCount()).toBe(0);
  expect(cloudState.keys()).toHaveLength(0);
});
