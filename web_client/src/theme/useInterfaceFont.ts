import { useEffect, useRef, useState } from 'react';
import { useFontAssets } from './fonts';
import { acquireFont, type FontLease } from './fontResource';

// The previous face stays visible until its replacement has decoded. A cancelled
// request can still finish decoding after the user switched again or signed out.
export function useInterfaceFont(id: string) {
  const fonts = useFontAssets(id !== 'system');
  const source = fonts.data?.options.find((option) => option.id === id)?.url;
  const active = useRef<FontLease | undefined>(undefined);
  const [status, setStatus] = useState<'ready' | 'loading' | 'failed'>('ready');
  const [attempt, retry] = useState(0);

  const reset = () => {
    document.documentElement.style.removeProperty('--anx-ui-font');
    active.current?.release();
    active.current = undefined;
  };
  useEffect(() => reset, []);

  useEffect(() => {
    if (!source) {
      reset();
      setStatus('ready');
      return;
    }
    const lease = acquireFont(source);
    let live = true;
    let committed = false;
    setStatus('loading');
    void lease.loaded.then(({ face }) => {
      if (!live) return;
      lease.install();
      document.documentElement.style.setProperty('--anx-ui-font', face.family + ', var(--anx-system-font)');
      active.current?.release();
      active.current = lease;
      committed = true;
      setStatus('ready');
    }).catch(() => {
      lease.release();
      if (live) setStatus('failed');
    });
    return () => {
      live = false;
      if (!committed) lease.release();
    };
  }, [source, attempt]);

  if (id === 'system') return { status: 'ready' as const };
  if (!source && fonts.isPending) return { status: 'loading' as const };
  if (!source || status === 'failed') {
    return {
      status: 'failed' as const,
      usingPrevious: !!source && !!active.current,
      retry: () => source ? retry((n) => n + 1) : void fonts.refetch(),
    };
  }
  return { status };
}
