import { useEffect, useRef, useState } from 'react';
import { fetchFont, useFontAssets } from './fonts';

let nextFamily = 0;

// The previous face stays visible until its replacement has decoded. A cancelled
// request can still finish decoding after the user switched again or signed out.
export function useInterfaceFont(id: string) {
  const fonts = useFontAssets(id !== 'system');
  const source = fonts.data?.options.find((option) => option.id === id)?.url;
  const active = useRef<FontFace | null>(null);
  const [status, setStatus] = useState<'ready' | 'loading' | 'failed'>('ready');
  const [attempt, retry] = useState(0);

  useEffect(() => {
    const reset = () => {
      document.documentElement.style.removeProperty('--anx-ui-font');
      if (active.current) document.fonts.delete(active.current);
      active.current = null;
    };
    if (!source) {
      reset();
      setStatus('ready');
      return;
    }
    const controller = new AbortController();
    const { signal } = controller;
    setStatus('loading');
    void (async () => {
      try {
        const response = await fetchFont(source, signal);
        if (!response.ok) throw Error();
        const face = await new FontFace('AnxUI' + ++nextFamily, await response.arrayBuffer()).load();
        if (signal.aborted) return;
        document.fonts.add(face);
        document.documentElement.style.setProperty('--anx-ui-font', face.family + ', var(--anx-system-font)');
        if (active.current) document.fonts.delete(active.current);
        active.current = face;
        setStatus('ready');
      } catch {
        if (signal.aborted) return;
        reset();
        setStatus('failed');
      }
    })();
    return () => controller.abort();
  }, [source, attempt]);

  useEffect(() => () => {
    document.documentElement.style.removeProperty('--anx-ui-font');
    if (active.current) document.fonts.delete(active.current);
    active.current = null;
  }, []);

  if (id === 'system') return { status: 'ready' as const };
  if (!source && fonts.isPending) return { status: 'loading' as const };
  if (!source || status === 'failed') {
    return {
      status: 'failed' as const,
      retry: () => source ? retry((n) => n + 1) : void fonts.refetch(),
    };
  }
  return { status };
}
