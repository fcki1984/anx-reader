import { useEffect, useRef, useState } from 'react';
import { acquireFont, type FontLease } from '../theme/fontResource';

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
  const request = path ? options.find((font) => font.name === name)?.url : undefined;
  const [applied, setApplied] = useState<AppliedFont>({ name: 'system', path: '', url: '' });
  const [status, setStatus] = useState<ReaderFontStatus>('ready');
  const [attempt, setAttempt] = useState(0);
  const active = useRef<FontLease | undefined>(undefined);
  const releasing = useRef(new Map<FontLease, number>());

  const apply = (next: AppliedFont, lease?: FontLease) => {
    const previous = active.current;
    active.current = lease;
    setApplied(next);
    if (!previous) return;
    // Main and reference frames receive separate style messages.
    releasing.current.set(previous, window.setTimeout(() => {
      releasing.current.delete(previous);
      previous.release();
    }, 2000));
  };

  useEffect(() => () => {
    for (const [lease, timer] of releasing.current) {
      window.clearTimeout(timer);
      lease.release();
    }
    releasing.current.clear();
    active.current?.release(true);
    active.current = undefined;
  }, []);

  useEffect(() => {
    if (!path) {
      apply({ name, path: '', url: '' });
      setStatus('ready');
      return;
    }
    if (!request) {
      setStatus(optionsLoading ? 'loading' : 'error');
      if (!optionsLoading && applied.name === name) apply({ name: 'system', path: '', url: '' });
      return;
    }

    const lease = acquireFont(request);
    let live = true;
    let committed = false;
    setStatus('loading');
    void lease.loaded.then(({ url }) => {
      if (!live) return;
      if (!url) throw Error('Font URL unavailable');
      committed = true;
      apply({ name, path, url }, lease);
      setStatus('ready');
    }).catch(() => {
      lease.release();
      if (live) setStatus('error');
    });
    return () => {
      live = false;
      if (!committed) lease.release();
    };
  }, [name, path, request, optionsLoading, attempt]);

  const retry = () => {
    reloadOptions();
    setAttempt((value) => value + 1);
  };

  return { ...applied, status, retry };
}
