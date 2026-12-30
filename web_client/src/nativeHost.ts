import { useEffect, useState, useSyncExternalStore } from 'react';
import { useLocation } from 'react-router-dom';
import { outbox } from './api/client';
import { cloudState } from './api/cloudState';
import { cloudAvailable, connectionEpoch } from './api/cloudConnection';
import { notify } from './components/Notifications';

type Identity = { libraryId: string; generation: string; deviceId: string };
type Bridge = { callHandler: (name: string, message: Record<string, unknown>) => Promise<unknown> };
type Commands = {
  action: (action: string, value?: number) => void;
  back: () => void;
  checkpoint: (id: number) => void;
  speech: (event: Record<string, unknown>) => void;
};
const host = () => window as Window & { flutter_inappwebview?: Bridge; __anxOnline?: Commands };
const entry = typeof window !== 'undefined' && window.top === window &&
  new URLSearchParams(location.search).get('anxClient') === '1' ? location.pathname : '';
export const nativeManagement = entry === '/';
const listeners = new Set<() => void>();
let active = false;
let closing = false;
function setActive(value: boolean) {
  if (value === active) return;
  active = value;
  listeners.forEach(fn => fn());
}
function subscribe(fn: () => void) {
  listeners.add(fn);
  return () => { listeners.delete(fn); };
}
export function useNativeHost() {
  return useSyncExternalStore(subscribe, () => active, () => false);
}
async function send(type: string, data?: Record<string, unknown>) {
  if (!entry || window.top !== window) return false;
  try {
    return await host().flutter_inappwebview?.callHandler('anxOnline', { ...data, type }) === true;
  } catch {
    return false;
  }
}
export async function nativeSpeechCommand(data: Record<string, unknown>): Promise<boolean> {
  if (!active || (data.op !== 'stop' && (closing || !cloudAvailable()))) return false;
  return send('speech', data);
}

export async function nativeExport(data: Record<string, unknown>): Promise<boolean | null> {
  if (!active) return null;
  if (!cloudAvailable() || closing) return false;
  return send('export', data);
}

export function nativeExternalLink(event: { preventDefault(): void; currentTarget: HTMLAnchorElement }) {
  if (!active) return;
  event.preventDefault();
  openExternal(event.currentTarget.href);
}

export function openExternal(url: string) {
  if (!active) {
    window.open(url, '_blank', 'noopener,noreferrer');
    return;
  }
  if (!cloudAvailable() || !/^https?:\/\//i.test(url)) return;
  void send('external', { url }).then(ok => {
    if (!ok && active) notify('未能打开外部链接');
  });
}

export function nativeReaderState(state: Record<string, unknown> | null) {
  if (active) void send('reader', { state });
}

// Do not tear down the page while an online save or the undo window is open.
// The host receives only a status, never a draft, a credential or a CFI.
async function settle() {
  const epoch = connectionEpoch();
  if (!active || !cloudAvailable()) return false;
  window.dispatchEvent(new Event('anx:native-leave'));
  try {
    await cloudState.flush();
    const ready = await outbox.settle();
    return ready && active && cloudAvailable() && epoch === connectionEpoch();
  } catch {
    return false;
  }
}
export async function leaveNativeHost() {
  if (!active || closing) return;
  closing = true;
  try {
    if (await settle() && await send('close')) return;
    if (active) {
      window.dispatchEvent(new Event('anx:native-resume'));
      if (outbox.pending().some(item => item.conflict)) {
        window.dispatchEvent(new Event('anx:native-conflict'));
      } else {
        notify('还没能确认保存结果，请检查连接后再试。');
      }
    }
  } finally { closing = false; }
}

const commands: Commands = {
  action(action, value) {
    if (active && !closing) window.dispatchEvent(
      new CustomEvent('anx:native-reader-action', { detail: { action, value } }),
    );
  },
  back() {
    if (!active || closing) return;
    const dialog = Array.from(document.querySelectorAll<HTMLDialogElement>('dialog[open]')).at(-1);
    if (dialog) {
      if (typeof dialog.requestClose === 'function') dialog.requestClose();
      else if (dialog.dispatchEvent(new Event('cancel', { cancelable: true }))) dialog.close();
      return;
    }
    const input = document.activeElement;
    if (input instanceof HTMLElement && input.matches('input, textarea, [contenteditable=true]')) {
      input.blur();
      return;
    }
    if (history.state?.anxReaderLayer || history.state?.idx > 0) history.back();
    else void leaveNativeHost();
  },
  speech(event) {
    if (active && cloudAvailable()) {
      window.dispatchEvent(new CustomEvent('anx:native-speech', { detail: event }));
    }
  },
  checkpoint(id) {
    if (!active || !Number.isSafeInteger(id) || id < 1) return;
    void settle().then(async ok => {
      if (!ok) {
        window.dispatchEvent(new Event('anx:native-resume'));
        if (outbox.pending().some(item => item.conflict)) {
          window.dispatchEvent(new Event('anx:native-conflict'));
        } else {
          notify('云端还没确认最近的更改。请核对连接后重试。');
        }
      }
      await send('flushed', { id, ok });
    });
  },
};

// A query hint is not a credential. The host verifies the identity returned by
// the authenticated service against its active, device-bound visit.
export function useNativeCloudHost(me: Identity | undefined | null, ready: boolean,
  loading: boolean, changed: boolean, paused: boolean) {
  const { pathname } = useLocation();
  const [ordinaryBrowser, setOrdinaryBrowser] = useState(false);
  const enabled = useNativeHost();
  const deviceId = me?.deviceId, libraryId = me?.libraryId, generation = me?.generation;
  useEffect(() => {
    if (!entry || ordinaryBrowser || (loading && !changed && !paused)) return;
    const startTime = Date.now();
    let cancelled = false;
    let timer: number | undefined;
    const start = () => {
      if (cancelled) return;
      if (!host().flutter_inappwebview?.callHandler) {
        // A web link may have been copied with the entry hint. A browser
        // without the native interface still uses its own authenticated UI.
        if (Date.now() - startTime >= 5000) return setOrdinaryBrowser(true);
        timer = window.setTimeout(start, 100);
        return;
      }
      if (changed || paused || !deviceId || !libraryId || !generation) {
        void send(changed ? 'changed' : me === null ? 'revoked' : 'offline');
        return;
      }
      if (!ready) return;
      void send('ready', { deviceId, libraryId, generation }).then(ok => {
        if (cancelled || !ok) return;
        host().__anxOnline = commands;
        setActive(true);
      });
    };
    start();
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      delete host().__anxOnline;
      setActive(false);
    };
  }, [deviceId, libraryId, generation, me === null, ready, loading, paused, changed, ordinaryBrowser]);
  useEffect(() => {
    if (enabled && pathname === '/' && entry !== '/') void leaveNativeHost();
  }, [enabled, pathname]);
  return !!entry && !enabled && !ordinaryBrowser;
}
