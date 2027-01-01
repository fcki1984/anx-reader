import { cloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';

export const speechLimitChanged = 'anx:speech-limit';
export const speechLimits = [0, 1, 2, 4, 8];
export const speechLimitKey = () => libraryStorageKey('speech.cacheMiB');
export function parseCacheLimit(value: string) {
  const n = Number(value);
  return /^\d+$/.test(value) && Number.isSafeInteger(n) ? n : undefined;
}

export function speechLimit() {
  try {
    const raw = cloudState.getItem(speechLimitKey());
    if (raw !== null) return parseCacheLimit(raw) ?? 8;
  } catch {
    // The limit is optional. Speech data never goes in cloudState.
  }
  return 8;
}

// Each open player owns its own audio and input keys. Only the numeric limit
// survives closing the player. A clear also invalidates pending synthesis.
export class SpeechMemory {
  private entries = new Map<string, Blob>();
  private maximum = speechLimit() * 1024 ** 2;
  bytes = 0;
  revision = 0;
  get enabled() {
    return this.maximum > 0;
  }
  setLimit(mib: number) {
    this.maximum = mib * 1024 ** 2;
    if (!mib) this.clear();
    else this.trim();
  }
  clear() {
    this.entries.clear();
    this.bytes = 0;
    this.revision++;
  }
  get(id: string) {
    const blob = this.entries.get(id);
    if (blob) {
      this.entries.delete(id);
      this.entries.set(id, blob);
    }
    return blob;
  }
  delete(id: string) {
    this.bytes -= this.entries.get(id)?.size ?? 0;
    this.entries.delete(id);
  }
  put(id: string, blob: Blob, revision: number) {
    if (revision !== this.revision || blob.size > this.maximum || !blob.size) return;
    this.delete(id);
    this.entries.set(id, blob);
    this.bytes += blob.size;
    this.trim();
  }
  private trim() {
    for (const id of this.entries.keys()) {
      if (this.bytes <= this.maximum) break;
      this.delete(id);
    }
  }
}
