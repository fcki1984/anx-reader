import { requestJson } from './client';
import { cloudAvailable, connectionEpoch, reportConnectionLoss } from './cloudConnection';
import {
  bindCloudState, checkReceipt, cloudState, resetCloudState, saveReviewReceiver, snapshotReceiver,
  UnconfirmedSave, type SaveIssue, type WebIdentity,
} from './cloudState';
import { readingTab } from './readingOutbox';

type Snapshot = { entries: Record<string, string>; revision: number; full: boolean };
type Library = {
  identity: WebIdentity;
  epoch: number;
  revision: number;
  reading?: Promise<void>;
  again: boolean;
};

let current: Library | undefined;
const path = '/api/web/state';
const headers = (id: WebIdentity) => ({ 'X-Anx-Device': id.deviceId, 'X-Anx-Tab': readingTab });
const active = (lib: Library) => current === lib && cloudAvailable() && lib.epoch === connectionEpoch();

// Long uploads and reads may legitimately take more than 15 seconds. XHR
// exposes progress in both directions. Keep requestJson's session checks,
// receipt handling and cancellation, and time out only an idle transfer.
const idleMs = 15000;
function stateTransfer(url: string, { method, headers, signal, body }: RequestInit) {
  return new Promise<Response>((resolve, reject) => {
    signal?.throwIfAborted();
    const xhr = new XMLHttpRequest();
    xhr.open(method ?? 'GET', url);
    xhr.withCredentials = true;
    xhr.responseType = 'arraybuffer';
    new Headers(headers).forEach((value, key) => xhr.setRequestHeader(key, value));
    if (method === 'GET') xhr.setRequestHeader('Cache-Control', 'no-store, no-cache');
    let timer: number;
    const abort = () => xhr.abort();
    const progress = () => {
      clearTimeout(timer);
      timer = window.setTimeout(() => {
        reject(new DOMException('云端传输长时间没有进展', 'TimeoutError'));
        xhr.abort();
      }, idleMs);
    };
    xhr.upload.onprogress = xhr.upload.onload = xhr.onprogress = progress;
    xhr.onreadystatechange = () => { if (xhr.readyState === 2) progress(); };
    xhr.onload = () => {
      if (!xhr.status) return reject(new TypeError('云端传输中断'));
      const empty = [204, 205, 304].includes(xhr.status);
      resolve(new Response(empty ? null : xhr.response, { status: xhr.status }));
    };
    xhr.onerror = () => reject(new TypeError('云端传输中断'));
    xhr.onabort = () => reject(signal?.reason ?? new DOMException('已取消', 'AbortError'));
    xhr.onloadend = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', abort);
    };
    xhr.send(typeof body === 'string' ? body : null);
    signal?.addEventListener('abort', abort, { once: true });
    progress();
  });
}

async function snapshot(lib: Library, signal?: AbortSignal, full = false) {
  const data = await requestJson<Snapshot>(full || lib.revision < 0 ? path : path + '?since=' + lib.revision, {
    headers: headers(lib.identity),
    cache: 'no-store',
    signal,
  }, stateTransfer);
  signal?.throwIfAborted();
  if (!data || !Number.isSafeInteger(data.revision) || data.revision < 0 ||
      typeof data.full !== 'boolean' || (!data.full && (full || lib.revision < 0 || data.revision < lib.revision)) ||
      !data.entries || Array.isArray(data.entries) || typeof data.entries !== 'object' ||
      Object.values(data.entries).some((value) => typeof value !== 'string')) {
    throw Error('未能读取完整的云端设置');
  }
  return data;
}

export function closeWebState() {
  // A cancelled or failed initial read has not consumed the recovery copy.
  const loading = current?.revision === -1;
  current = undefined;
  resetCloudState(!cloudAvailable() || loading);
}

export async function openWebState(identity: WebIdentity, signal?: AbortSignal) {
  signal?.throwIfAborted();
  if (current) closeWebState();
  const lib: Library = { identity, epoch: connectionEpoch(), revision: -1, again: false };
  current = lib;
  const data = await snapshot(lib, signal);
  if (!active(lib)) throw new DOMException('书库已切换', 'AbortError');
  lib.revision = data.revision;
  bindCloudState(identity, data.entries, async (updates) => {
    if (!active(lib)) throw Error('书库已切换');
    const body = JSON.stringify({ updates });
    // Leave room in the shared 64 KiB keepalive quota for a progress update.
    const keepalive = body.length <= 48 * 1024 && new TextEncoder().encode(body).byteLength <= 48 * 1024;
    const result = await requestJson<{ entries: Record<string, string | null>; revision: number; baseRevision?: number }>(path, {
      method: 'PATCH',
      headers: headers(identity),
      body,
      // A small, already-issued edit may finish across a tab close.
      keepalive,
      signal: keepalive ? AbortSignal.timeout(idleMs) : undefined,
    }, keepalive ? undefined : stateTransfer);
    if (!active(lib)) throw new DOMException('书库已切换', 'AbortError');
    if (!result || !Number.isSafeInteger(result.revision) || result.revision < lib.revision ||
        (result.baseRevision !== undefined &&
          (!Number.isSafeInteger(result.baseRevision) || result.baseRevision < 0 ||
            (result.revision !== result.baseRevision && result.revision !== result.baseRevision + 1)))) {
      throw new UnconfirmedSave();
    }
    checkReceipt(updates, result.entries);
    // The receipt does not contain intervening changes from other pages.
    // Only advance the read cursor when the server confirms the exact base.
    if (result.revision === lib.revision + 1 && result.baseRevision === lib.revision) {
      lib.revision = result.revision;
    }
    return result.entries;
  });
}

// Read before either retrying or abandoning a held edit. Unrelated SSE
// changes still belong to the normal snapshot cursor.
export async function reviewSave(issue: SaveIssue, retry: boolean) {
  const lib = current;
  const apply = saveReviewReceiver(issue);
  if (!lib || !active(lib) || !apply) return;
  await cloudState.flush(true);
  if (!active(lib)) return;
  const data = await snapshot(lib, undefined, true);
  if (!active(lib)) return;
  if (data.revision < lib.revision) throw new UnconfirmedSave();
  apply(data.entries[issue.key] ?? null, retry);
  await cloudState.flush(true);
}

// SSE carries revision hints only. Re-read once for a burst of hints. If a
// local edit passed a GET in flight, finish its PATCH before trying again.
export function refreshWebState(revision?: number): Promise<void> {
  const lib = current;
  if (!lib || !active(lib) || lib.revision < 0 || revision === lib.revision) return Promise.resolve();
  if (lib.reading) {
    lib.again = true;
    return lib.reading;
  }
  lib.reading = (async () => {
    do {
      lib.again = false;
      await cloudState.flush(true);
      if (!active(lib)) return;
      const apply = snapshotReceiver();
      const data = await snapshot(lib);
      if (!active(lib)) return;
      if (apply(data.entries, data.full)) lib.revision = data.revision;
      else lib.again = true;
    } while (lib.again && active(lib));
  })().catch(() => {
    if (active(lib)) reportConnectionLoss('暂时无法刷新云端设置');
  }).finally(() => { lib.reading = undefined; });
  return lib.reading;
}
