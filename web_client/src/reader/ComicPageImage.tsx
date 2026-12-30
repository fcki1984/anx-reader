import { useEffect, useRef, useState, type CSSProperties } from 'react';
import { libraryChangeEvent, sessionCheckEvent } from '../api/client';

interface Props {
  url: string;
  page: number;
  active: boolean;
  strip: boolean;
  preview: boolean;
  failed: () => void;
  style: CSSProperties;
  loaded: (img: HTMLImageElement) => void;
  skip?: () => void;
}

async function recoverPage(url: string, signal: AbortSignal) {
  // The original img request has no HTTP status. Only a failed, needed page
  // takes this path. This response itself supplies the pixels, not a probe.
  const response = await fetch(url, { signal, cache: 'reload', credentials: 'same-origin' });
  if (response.ok && response.headers.get('content-type')?.startsWith('image/')) {
    return await response.blob();
  }
  if (response.status < 500 && response.headers.get('content-type')?.includes('application/json')) {
    const { error } = await response.json();
    if (response.status === 401 && error === 'unauthorized') {
      window.dispatchEvent(new Event(sessionCheckEvent));
      return '正在确认登录状态';
    }
    if (response.status === 409 && error === 'library_changed') {
      window.dispatchEvent(new Event(libraryChangeEvent));
      return '书库已切换，请重新打开';
    }
    if (response.status === 409 && error === 'comic_changed') return '漫画已更换，请重新打开';
    if (response.status === 404 && ['comic_not_found', 'blob_not_found', 'file_missing'].includes(error))
      return '找不到漫画原件';
    if (response.status === 422 && error === 'invalid_cbz_page') return '暂时无法解码此页';
  }
  return null;
}

const delays = [350, 1100];

export function ComicPageImage({ url, page, active, strip, preview, style, loaded, failed, skip }: Props) {
  const [failure, setFailure] = useState<{ attempt: number; message?: string }>();
  const [replacement, setReplacement] = useState<string>();
  const errorPanel = useRef<HTMLDivElement>(null);
  const [visible, setVisible] = useState(false);
  const attempts = useRef(0);

  useEffect(() => {
    if (!replacement) return;
    return () => URL.revokeObjectURL(replacement);
  }, [replacement]);

  // A second page can already be visible below the top tile in strip mode.
  // Never run recovery loops for offscreen buffers or drag previews.
  useEffect(() => {
    if (!strip || !failure || !errorPanel.current || typeof IntersectionObserver === 'undefined') return;
    const observer = new IntersectionObserver(([entry]) => setVisible(entry.isIntersecting));
    observer.observe(errorPanel.current.parentElement!);
    return () => observer.disconnect();
  }, [strip, !!failure]);

  // Strip tiles can stay mounted after leaving the viewport. A deliberate
  // return starts a fresh attempt, even if the earlier retries were exhausted.
  const wasActive = useRef(active);
  useEffect(() => {
    if (active && !wasActive.current && failure && (failure.message || failure.attempt >= delays.length)) {
      setFailure({ attempt: 0 });
    }
    wasActive.current = active;
  }, [active, failure]);
  const needed = !preview && (active || (strip && visible));
  useEffect(() => {
    if (!failure || !needed || failure.message || failure.attempt >= delays.length) return;
    const controller = new AbortController();
    const timer = window.setTimeout(async () => {
      const timeout = window.setTimeout(() => controller.abort('timeout'), 12000);
      const result = await recoverPage(url, controller.signal).catch(() => null);
      clearTimeout(timeout);
      if (controller.signal.aborted && controller.signal.reason !== 'timeout') return;
      attempts.current = failure.attempt + 1;
      if (result instanceof Blob) {
        setReplacement(URL.createObjectURL(result));
        setVisible(false);
        setFailure(undefined);
      } else {
        setFailure({ attempt: attempts.current, message: result ?? undefined });
      }
    }, failure.attempt < 0 ? 0 : delays[failure.attempt]);
    return () => {
      clearTimeout(timer);
      controller.abort();
    };
  }, [failure, needed, url]);

  if (failure && preview) return null;
  if (failure) {
    const retrying = !failure.message && failure.attempt < delays.length;
    return (
      <div
        ref={errorPanel}
        className="sticky top-1/3 mx-auto flex min-h-16 w-fit max-w-full flex-wrap items-center justify-center gap-x-1 rounded-xl bg-black/85 p-2 text-sm text-white shadow-lg"
        onClick={(event) => event.stopPropagation()}
      >
        <span role="status">第 {page} 页{failure.message ? ' · ' + failure.message : retrying ? '正在重新加载…' : '加载失败'}</span>
        <button className="min-h-11 min-w-11 rounded-lg px-1.5 underline underline-offset-4" onClick={() => setFailure({ attempt: -1 })}>重试</button>
        {skip && <button className="min-h-11 min-w-11 rounded-lg px-1.5 underline underline-offset-4" onClick={skip}>跳过此页</button>}
      </div>
    );
  }
  return (
    <img
      src={replacement ?? url}
      draggable={false}
      fetchPriority={active ? 'high' : 'low'}
      alt={'第 ' + page + ' 页'}
      onLoad={(e) => loaded(e.currentTarget)}
      onError={() => {
        failed();
        setReplacement(undefined);
        setFailure({ attempt: attempts.current });
      }}
      className="absolute max-w-none select-none"
      style={style}
    />
  );
}
