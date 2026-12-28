import { useEffect, useRef, useState } from 'react';
import { fetchFont } from '../theme/fonts';

export type ReaderFontOption = { name: string; url: string };
export type ReaderFontStatus = 'ready' | 'loading' | 'error';

type AppliedFont = { name: string; path: string; url: string };

/** Keep the last decoded face active until the newly selected face is ready. */
export function useReaderFont(
  name: string,
  path: string,
  options: readonly ReaderFontOption[],
  optionsLoading: boolean,
  reloadOptions: () => void,
) {
  const option = path ? options.find((font) => font.name === name) : undefined;
  const request = option?.url ?? '';
  const [applied, setApplied] = useState<AppliedFont>({ name: 'system', path: '', url: '' });
  const [status, setStatus] = useState<ReaderFontStatus>('ready');
  const [attempt, setAttempt] = useState(0);
  const urls = useRef(new Set<string>());
  const releaseTimers = useRef(new Map<string, number>());
  const appliedRef = useRef<AppliedFont>({ name: 'system', path: '', url: '' });

  const releaseUrl = (url: string) => {
    if (!url || !urls.current.delete(url)) return;
    const timer = releaseTimers.current.get(url);
    if (timer !== undefined) window.clearTimeout(timer);
    releaseTimers.current.delete(url);
    URL.revokeObjectURL(url);
  };

  const setAppliedFont = (next: AppliedFont) => {
    const previous = appliedRef.current;
    appliedRef.current = next;
    setApplied(next);
    if (!previous.url || previous.url === next.url) return;
    // The main reader and a reference pane receive the same blob URL through
    // separate postMessage calls. Let both apply their new style before
    // invalidating a URL they may still be reading.
    const oldTimer = releaseTimers.current.get(previous.url);
    if (oldTimer !== undefined) window.clearTimeout(oldTimer);
    releaseTimers.current.set(previous.url, window.setTimeout(() => releaseUrl(previous.url), 2000));
  };

  useEffect(() => () => {
    for (const timer of releaseTimers.current.values()) window.clearTimeout(timer);
    releaseTimers.current.clear();
    for (const url of urls.current) URL.revokeObjectURL(url);
    urls.current.clear();
  }, []);

  useEffect(() => {
    if (!path) {
      setAppliedFont({ name, path: '', url: '' });
      setStatus('ready');
      return;
    }
    if (!request) {
      if (optionsLoading) {
        setStatus('loading');
        return;
      }
      setStatus('error');
      // A selected file that disappeared cannot remain active. A failed new
      // selection keeps the previous successfully decoded face in place.
      if (appliedRef.current.name === name) setAppliedFont({ name: 'system', path: '', url: '' });
      return;
    }

    const controller = new AbortController();
    let candidate = '';
    let committed = false;
    setStatus('loading');
    void fetchFont(request, controller.signal)
      .then(async (response) => {
        if (!response.ok) throw new Error('font request failed');
        const data = await response.blob();
        if (controller.signal.aborted) return;
        candidate = URL.createObjectURL(data);
        // FontFace.load forces the browser to parse and decode the bytes before
        // the reader is told to use this URL.
        const face = new FontFace('AnxReaderFontCheck', `url(${JSON.stringify(candidate)})`);
        await face.load();
        if (controller.signal.aborted) return;
        urls.current.add(candidate);
        committed = true;
        setAppliedFont({ name, path, url: candidate });
        setStatus('ready');
      })
      .catch(() => {
        if (!controller.signal.aborted) setStatus('error');
        if (candidate && !committed) {
          URL.revokeObjectURL(candidate);
          candidate = '';
        }
      })
      .finally(() => {
        if (controller.signal.aborted && candidate && !committed) {
          URL.revokeObjectURL(candidate);
          candidate = '';
        }
      });
    return () => {
      controller.abort();
    };
  }, [name, path, request, optionsLoading, attempt]);

  const retry = () => {
    reloadOptions();
    setAttempt((value) => value + 1);
  };

  return {
    name: applied.name,
    path: applied.path,
    url: applied.url,
    status,
    retry,
  };
}
