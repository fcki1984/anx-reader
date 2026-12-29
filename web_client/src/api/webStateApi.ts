import { requestJson } from './client';
import { cloudAvailable, connectionEpoch, reportConnectionLoss } from './cloudConnection';
import { bindCloudState, cloudState, resetCloudState, snapshotReceiver, type WebIdentity } from './cloudState';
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

async function snapshot(lib: Library, signal?: AbortSignal) {
  const timeout = AbortSignal.timeout(15000);
  const data = await requestJson<Snapshot>(lib.revision < 0 ? path : path + '?since=' + lib.revision, {
    headers: headers(lib.identity),
    cache: 'no-store',
    signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
  });
  signal?.throwIfAborted();
  if (!data || !Number.isSafeInteger(data.revision) || data.revision < 0 ||
      typeof data.full !== 'boolean' || (!data.full && (lib.revision < 0 || data.revision < lib.revision)) ||
      !data.entries || Array.isArray(data.entries) || typeof data.entries !== 'object' ||
      Object.values(data.entries).some((value) => typeof value !== 'string')) {
    throw Error('未能读取完整的云端设置');
  }
  return data;
}

export function closeWebState() {
  current = undefined;
  resetCloudState();
}

export async function openWebState(identity: WebIdentity, signal?: AbortSignal) {
  signal?.throwIfAborted();
  closeWebState();
  const lib: Library = { identity, epoch: connectionEpoch(), revision: -1, again: false };
  current = lib;
  const data = await snapshot(lib, signal);
  if (!active(lib)) throw new DOMException('书库已切换', 'AbortError');
  lib.revision = data.revision;
  bindCloudState(identity, data.entries, async (updates) => {
    if (!active(lib)) throw Error('书库已切换');
    const body = JSON.stringify({ updates });
    const result = await requestJson<{ entries: Record<string, string | null>; revision: number; baseRevision?: number }>(path, {
      method: 'PATCH',
      headers: headers(identity),
      body,
      // Let a small, already-issued edit finish across a tab close. Leave
      // room in the shared 64 KiB keepalive quota for a progress update.
      keepalive: new TextEncoder().encode(body).byteLength <= 48 * 1024,
      signal: AbortSignal.timeout(15000),
    });
    // The receipt does not contain intervening changes from other pages.
    // Only advance the read cursor when the server confirms the exact base.
    if (result.revision === lib.revision + 1 && result.baseRevision === lib.revision) {
      lib.revision = result.revision;
    }
    return result.entries;
  });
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
      await cloudState.flush();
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
