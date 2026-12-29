import { useEffect, useState } from 'react';

// A slow response is still a valid response. Offer an escape, without
// timing it out, overwriting the saved position or declaring a corrupt file.
export function OpeningStatus({ stage, error, retry, recovery, exit }: {
  stage: string;
  error?: string | null;
  retry: () => void;
  recovery?: { label: string; open: () => void };
  exit: { leave: () => void; label: string };
}) {
  const [slow, setSlow] = useState(false);
  useEffect(() => {
    const timer = window.setTimeout(() => setSlow(true), 12000);
    return () => window.clearTimeout(timer);
  }, []);
  return (
    <div role={error ? 'alert' : 'status'}
      className="absolute inset-0 z-10 flex flex-col items-center justify-center gap-3 p-6 text-center text-sm"
      style={error || slow ? { background: 'var(--anx-surface)', color: 'var(--anx-on-surface)' } : undefined}>
      {error ? <><strong className="text-base">未能打开书籍</strong><span>{error}</span></> : stage}
      {(error || slow) && (
        <>
          {!error && <span>这次用时较长，可以继续等待或重新打开。</span>}
          {recovery && <span>翻页后才会保存新位置。</span>}
          <div className="flex flex-wrap justify-center gap-2">
            <button type="button" className="rounded-xl bg-[var(--anx-primary)] px-4 py-3 text-[var(--anx-on-primary)]" onClick={retry}>重试</button>
            {recovery && <button type="button" className="rounded-xl border px-4 py-3" onClick={recovery.open}>{recovery.label}</button>}
            <button type="button" className="rounded-xl px-4 py-3" onClick={exit.leave}>{exit.label}</button>
          </div>
        </>
      )}
    </div>
  );
}

export function frameStarted(frame: HTMLIFrameElement) {
  try {
    return !!(frame.contentWindow as (Window & { __anxFrameReady?: boolean }) | null)?.__anxFrameReady;
  } catch {
    return false;
  }
}
