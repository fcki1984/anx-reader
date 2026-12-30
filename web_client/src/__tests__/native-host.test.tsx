import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { endCloudVisit, resumeCloud, reportConnectionLoss } from '../api/cloudConnection';
import {
  leaveNativeHost, nativeExport, nativeReaderState, nativeSpeechCommand,
  openExternal, useNativeCloudHost, useNativeHost,
} from '../nativeHost';

type Message = Record<string, unknown>;
type TestBridge = {
  flutter_inappwebview?: { callHandler: typeof send };
  __anxOnline?: {
    checkpoint: (id: number) => void;
    back: () => void;
    action: (name: string, value: number) => void;
    speech: (event: Message) => void;
  };
};
const bridge = window as Window & TestBridge;
const service = vi.hoisted(() => {
  history.replaceState({}, '', '/read/test?anxClient=1');
  return {
    flush: vi.fn<() => Promise<void>>(),
    settle: vi.fn<() => Promise<boolean>>(),
    pending: vi.fn<() => { conflict: boolean }[]>(),
    notify: vi.fn(),
  };
});
vi.mock('../api/client', () => ({ outbox: service }));
vi.mock('../api/cloudState', () => ({ cloudState: service }));
vi.mock('../components/Notifications', () => ({ notify: service.notify }));

const identity = { libraryId: 'shelf', generation: 'g1', deviceId: 'phone' };
const send = vi.fn<(_name: string, _message: Message) => Promise<boolean>>();
function Page({ me = identity, changed = false, paused = false, loading = false,
  ready = true }: { me?: typeof identity | null; changed?: boolean; paused?: boolean;
  loading?: boolean; ready?: boolean }) {
  const waiting = useNativeCloudHost(me, ready, loading, changed, paused);
  return useNativeHost() ? 'native' : waiting ? 'waiting' : 'browser';
}

let root: Root;
const target = document.createElement('main');
const render = (props: Parameters<typeof Page>[0] = {}) => act(async () => {
  root.render(<MemoryRouter initialEntries={['/read/test']}><Page {...props} /></MemoryRouter>);
});
function messages() {
  return send.mock.calls.map(([name, data]) => {
    expect(name).toBe('anxOnline');
    return data;
  });
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  resumeCloud();
  vi.resetAllMocks();
  service.pending.mockReturnValue([]);
  service.flush.mockResolvedValue(undefined);
  service.settle.mockResolvedValue(true);
  send.mockResolvedValue(true);
  bridge.flutter_inappwebview = { callHandler: send };
  root = createRoot(target);
});
afterEach(() => {
  act(() => root.unmount());
  expect(bridge.__anxOnline).toBeUndefined();
  delete bridge.flutter_inappwebview;
  resumeCloud();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});
it('does not trust a copied query flag or a late reply from an old visit', async () => {
  await render({ loading: true, ready: false });
  expect(send).not.toHaveBeenCalled();
  expect(target.textContent).toBe('waiting');
  let allow!: (ok: boolean) => void;
  send.mockImplementationOnce(() => new Promise(resolve => { allow = resolve; }));
  await render();
  expect(messages()).toEqual([{ type: 'ready', ...identity }]);
  expect(bridge.__anxOnline).toBeUndefined();
  await render({ changed: true });
  await act(async () => allow(true));
  expect(bridge.__anxOnline).toBeUndefined();
  expect(messages().at(-1)).toEqual({ type: 'changed' });
  await render({ me: { ...identity, generation: 'g2' } });
  expect(target.textContent).toBe('native');
  expect(messages().at(-1)).toEqual({ type: 'ready', ...identity, generation: 'g2' });
  await render({ paused: true });
  expect(messages().at(-1)).toEqual({ type: 'offline' });
  expect(await nativeExport({})).toBeNull();
  await render({ me: null });
  expect(messages().at(-1)).toEqual({ type: 'revoked' });
});
it('keeps web controls when there is no native bridge and the link was copied', async () => {
  vi.useFakeTimers();
  delete bridge.flutter_inappwebview;
  await render();
  await act(async () => { vi.advanceTimersByTime(5100); });
  expect(target.textContent).toBe('browser');
  expect(send).not.toHaveBeenCalled();
});
it('keeps a denied visit hidden and has no access to commands or speech', async () => {
  send.mockResolvedValueOnce(false);
  await render();
  expect(bridge.__anxOnline).toBeUndefined();
  expect(target.textContent).toBe('waiting');
  expect(await nativeSpeechCommand({ op: 'speak' })).toBe(false);
  expect(messages()).toHaveLength(1);
});
it('only closes when both saved state and the current visit are confirmed', async () => {
  await render();
  const conflict = vi.fn();
  window.addEventListener('anx:native-conflict', conflict, { once: true });
  service.settle.mockResolvedValueOnce(false);
  service.pending.mockReturnValueOnce([{ conflict: true }]);
  await leaveNativeHost();
  expect(conflict).toHaveBeenCalledOnce();
  expect(messages()).toHaveLength(1);
  service.settle.mockImplementationOnce(async () => { endCloudVisit(); return true; });
  await leaveNativeHost();
  expect(messages()).toHaveLength(1);
  expect(service.notify).toHaveBeenCalledOnce();
  await Promise.all([leaveNativeHost(), leaveNativeHost()]);
  expect(service.flush).toHaveBeenCalledTimes(3);
  expect(messages().at(-1)).toEqual({ type: 'close' });
  expect(messages()).toHaveLength(2);
});
it('marks a failed checkpoint by its own identifier and never sends content', async () => {
  await render();
  service.flush.mockRejectedValueOnce(new Error('not confirmed'));
  await act(async () => {
    bridge.__anxOnline!.checkpoint(-1);
    bridge.__anxOnline!.checkpoint(3);
  });
  await act(async () => bridge.__anxOnline!.checkpoint(4));
  expect(messages().slice(1)).toEqual([
    { type: 'flushed', id: 3, ok: false },
    { type: 'flushed', id: 4, ok: true },
  ]);
});
it('dispatches only online exports, external links and audio, while allowing stop on loss', async () => {
  await render();
  nativeReaderState({ format: 'epub', visible: true });
  openExternal('javascript:void(0)');
  openExternal('https://reader.example.com/');
  expect(await nativeExport({ name: 'notes.md' })).toBe(true);
  expect(await nativeSpeechCommand({ op: 'resume' })).toBe(true);
  reportConnectionLoss();
  expect(await nativeExport({ name: 'draft.md' })).toBe(false);
  expect(await nativeSpeechCommand({ op: 'resume' })).toBe(false);
  expect(await nativeSpeechCommand({ op: 'stop' })).toBe(true);
  expect(messages().slice(1)).toEqual([
    { type: 'reader', state: { format: 'epub', visible: true } },
    { type: 'external', url: 'https://reader.example.com/' },
    { type: 'export', name: 'notes.md' },
    { type: 'speech', op: 'resume' },
    { type: 'speech', op: 'stop' },
  ]);
});
it('dismisses the top dialog and input before leaving the reader', async () => {
  await render();
  const dialog = document.createElement('dialog'), input = document.createElement('textarea');
  dialog.setAttribute('open', '');
  const dismiss = vi.fn(() => dialog.remove());
  Object.assign(dialog, { requestClose: dismiss });
  document.body.append(input, dialog);
  input.focus();
  bridge.__anxOnline!.back();
  expect(dismiss).toHaveBeenCalledOnce();
  bridge.__anxOnline!.back();
  expect(document.activeElement).not.toBe(input);
  input.remove();
  expect(messages()).toHaveLength(1);
  await act(async () => bridge.__anxOnline!.back());
  expect(messages().at(-1)).toEqual({ type: 'close' });
});
