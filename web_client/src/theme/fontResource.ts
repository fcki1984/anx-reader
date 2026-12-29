import { libraryStorageKey } from '../api/client';
import { onResourceClear } from '../reader/readerResources';

export async function fetchFont(url: string, signal: AbortSignal) {
  // Avoid starting a request for a view that immediately unmounts. Cancelling
  // a validation can cause the next view to fetch the entire font again.
  await Promise.resolve();
  signal.throwIfAborted();
  return fetch(url, {
    credentials: 'same-origin',
    signal,
    // Ask the browser to revalidate the cached face on a normal reload too.
    cache: url.startsWith('/api/assets/font/') ? 'no-cache' : 'default',
  });
}

type Decoded = { face: FontFace; url: string };
type Entry = {
  source: string;
  controller: AbortController;
  loaded: Promise<Decoded>;
  decoded?: Decoded;
  readers: number;
  installed: number;
  url: string;
  timer?: number;
  evicted?: boolean;
};

let family = 0;
const pool = new Map<string, Entry>();
let idle: Entry | undefined;

function dispose(entry: Entry) {
  entry.controller.abort();
  if (pool.get(entry.source) === entry) pool.delete(entry.source);
  if (entry === idle) idle = undefined;
  window.clearTimeout(entry.timer);
  if (entry.installed && entry.decoded) document.fonts.delete(entry.decoded.face);
  entry.installed = 0;
  if (entry.url) URL.revokeObjectURL(entry.url);
  entry.url = '';
}

onResourceClear((reason) => {
  for (const entry of pool.values()) {
    if (reason === 'session' || !entry.readers) dispose(entry);
    else entry.evicted = true; // Release after the last visible consumer.
  }
});

// The toolbar, excerpt card and reader may load the same file concurrently.
// Their selection and lifetime remain independent.
async function decode(entry: Entry) {
  const { signal } = entry.controller;
  const response = await fetchFont(entry.source, signal);
  if (!response.ok) throw Error('Font unavailable');
  const etag = response.headers.get('etag');
  const version = new URLSearchParams(entry.source.split('?')[1]).get('v');
  if (version && etag && etag !== '"' + version + '"') throw Error('Font changed');
  let source: ArrayBuffer | string;
  if (URL.createObjectURL) {
    const data = await response.blob();
    signal.throwIfAborted();
    entry.url = URL.createObjectURL(data);
    source = 'url(' + JSON.stringify(entry.url) + ')';
  } else {
    // Older document-only hosts may not have an object URL implementation.
    source = await response.arrayBuffer();
  }
  signal.throwIfAborted();
  const face = await new FontFace('AnxUI' + ++family, source).load();
  signal.throwIfAborted();
  return entry.decoded = { face, url: entry.url };
}

function create(source: string) {
  const entry = {
    source, controller: new AbortController(), readers: 0, installed: 0, url: '',
  } as Entry;
  entry.loaded = decode(entry).catch((error) => { dispose(entry); throw error; });
  pool.set(source, entry);
  return entry;
}

export function acquireFont(source: string) {
  const entry = pool.get(source) ?? create(source);
  const scope = libraryStorageKey('font');
  window.clearTimeout(entry.timer);
  if (idle === entry) idle = undefined;
  entry.readers++;
  let released = false;
  let installed = false;
  return {
    loaded: entry.loaded,
    install() {
      if (released || !entry.decoded || entry.controller.signal.aborted || scope !== libraryStorageKey('font'))
        throw Error('Font expired');
      if (installed) return;
      if (!entry.installed) document.fonts.add(entry.decoded.face);
      entry.installed++;
      installed = true;
    },
    release(keep = false) {
      if (released) return;
      released = true;
      if (installed && entry.installed && !--entry.installed && entry.decoded)
        document.fonts.delete(entry.decoded.face);
      if (--entry.readers || entry.controller.signal.aborted) return;
      // Retain at most the last selected, versioned reader font, briefly.
      // A replacement, removal, sign-out or cache clear discards it sooner.
      const params = new URLSearchParams(source.split('?')[1]);
      if (keep && !entry.evicted && entry.decoded && params.get('v') && params.get('libraryId') && params.get('generation') &&
          scope === libraryStorageKey('font')) {
        if (idle) dispose(idle);
        idle = entry;
        entry.timer = window.setTimeout(() => dispose(entry), 60_000);
      } else dispose(entry);
    },
  };
}

export type FontLease = ReturnType<typeof acquireFont>;

export function discardRemovedFonts(options: readonly { url: string }[]) {
  const previous = idle;
  if (previous && !options.some((font) => font.url === previous.source)) dispose(previous);
}
