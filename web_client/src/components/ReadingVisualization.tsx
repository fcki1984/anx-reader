import { useEffect, useRef, useState, type ReactNode } from 'react';
import type { AiCitation } from '../api/types';
import { createPortal } from 'react-dom';
import { ChartNoAxesCombined, X } from 'lucide-react';
import { authChangeKey, libraryChangeEvent, requestJson } from '../api/client';

interface Props {
  sessionId: string;
  revision: number;
  position: number;
  viewIndex?: number;
  view: unknown;
  citations?: AiCitation[];
  onDraft: (text: string) => void;
}

type Preview = { document: string; channel: string };

// Session data can describe a view but never supplies an iframe URL or code.
export function ReadingVisualization(props: Props) {
  const view = props.view as Record<string, unknown> | null;
  if (!view || typeof view.title !== 'string' || typeof view.text !== 'string') return null;
  const { sessionId, revision, position, citations } = props;
  const ids = Array.isArray(view.sources)
    ? [...new Set(view.sources.slice(0, 64).filter((n) => Number.isSafeInteger(n) && n > 0))]
    : [];
  // A model can name evidence numbers, never supply their targets or excerpts.
  const sources = ids.length ? (
    <ul className="space-y-2 py-1 text-sm">
      {ids.map((id) => {
        const source = citations?.find((c) => c.index === id);
        return (
          <li key={id}>
            [{id}]{' '}
            {source ? [source.bookTitle, source.chapter].filter(Boolean).join(' · ') || '原文' : '出处不可用'}
            {source?.excerpt && <p className="whitespace-pre-wrap opacity-80">{source.excerpt}</p>}
          </li>
        );
      })}
    </ul>
  ) : null;
  return (
    <Card
      key={JSON.stringify([sessionId, revision, position, props.viewIndex, view.available === true])}
      sources={sources}
      {...props}
      title={view.title.slice(0, 160)}
      text={view.text.slice(0, 4096)}
      available={view.available === true}
    />
  );
}

function Card({
  sessionId,
  revision,
  position,
  viewIndex,
  title,
  text,
  sources,
  available,
  onDraft,
}: Props & {
  title: string;
  text: string;
  sources: ReactNode;
  available: boolean;
}) {
  const [open, setOpen] = useState(false);
  return (
    <div className="my-2 min-w-0 rounded-xl border border-[var(--anx-outline-variant)] p-3 text-sm [overflow-wrap:anywhere]">
      <div className="flex items-center gap-2 font-semibold">
        <ChartNoAxesCombined className="shrink-0" size={17} />
        <span>{viewIndex != null && '视图 ' + (viewIndex + 1) + ' · '}{title}</span>
      </div>
      {text && <p className="mt-1 whitespace-pre-wrap break-words">{text}</p>}
      {sources && (
        <details>
          <summary className="cursor-pointer py-2">查看视图出处</summary>
          {sources}
        </details>
      )}
      {available && (
        <button
          type="button"
          aria-label={viewIndex != null ? '打开交互视图 ' + (viewIndex + 1) + ' · ' + title : undefined}
          aria-haspopup="dialog"
          className="min-h-11 cursor-pointer text-[var(--anx-primary)]"
          onClick={() => setOpen(true)}
        >
          打开交互视图
        </button>
      )}
      {available &&
        open &&
        createPortal(
          <Viewer
            sessionId={sessionId}
            revision={revision}
            position={position}
            viewIndex={viewIndex}
            title={title}
            text={text}
            sources={sources}
            close={() => setOpen(false)}
            onDraft={onDraft}
          />,
          document.body,
        )}
    </div>
  );
}

function Viewer({
  sessionId,
  revision,
  position,
  viewIndex,
  title,
  text,
  sources,
  close,
  onDraft,
}: Omit<Props, 'view'> & {
  title: string;
  text: string;
  sources: ReactNode;
  close: () => void;
}) {
  const modal = useRef<HTMLDialogElement>(null);
  const frame = useRef<HTMLIFrameElement>(null);
  const [preview, setPreview] = useState<Preview>();
  const [error, setError] = useState('');
  const [ready, setReady] = useState(false);
  const [draft, setDraft] = useState('');
  const closeRef = useRef(close);
  closeRef.current = close;
  useEffect(() => {
    const dialog = modal.current!;
    dialog.showModal();
    const ac = new AbortController();
    const stop = () => closeRef.current();
    const changed = (e: StorageEvent) => {
      if (!e.key || e.key === authChangeKey) stop();
    };
    window.addEventListener(libraryChangeEvent, stop);
    window.addEventListener('anx:cloud-paused', stop);
    window.addEventListener('storage', changed);
    const params = new URLSearchParams({
      sessionId,
      revision: String(revision),
      position: String(position),
      ...(viewIndex ? { viewIndex: String(viewIndex) } : {}),
      theme: getComputedStyle(document.documentElement).colorScheme,
      language: document.documentElement.lang || 'zh-CN',
    });
    let channel = '',
      active = false;
    const fail = () => {
      if (ac.signal.aborted) return;
      channel = '';
      active = false;
      setPreview(undefined);
      setDraft('');
      setError('交互视图未能加载，可查看文字回复。');
      ac.abort();
    };
    const timer = window.setTimeout(fail, 12000);
    function receive(event: MessageEvent) {
      // Only our freshly issued opaque host may relay a draft. The renderer
      // independently verifies the trusted gesture and limits each request.
      if (
        !channel ||
        !frame.current ||
        event.source !== frame.current.contentWindow ||
        event.origin !== 'null' ||
        event.data?.channel !== channel
      )
        return;
      const data = event.data;
      if (data.state === 'failed') fail();
      if (data.state === 'ready') {
        active = true;
        setReady(true);
        window.clearTimeout(timer);
      }
      if (active && data.state === 'draft' && typeof data.text === 'string' && data.text.length <= 16000)
        setDraft((previous) => previous || data.text.trim());
    }
    window.addEventListener('message', receive);
    // StrictMode remounts effects in development. Cancel its first attempt before fetching.
    const start = window.setTimeout(() => {
      void requestJson<Preview>('/api/ai/visualization?' + params, {
        cache: 'no-store',
        signal: ac.signal,
        headers: { 'X-Anx-Visualization': 'open' },
      })
        .then((p) => {
          if (ac.signal.aborted) return;
          if (
            typeof p.channel !== 'string' ||
            !p.channel ||
            typeof p.document !== 'string' ||
            p.document.length > 1024 * 1024
          )
            return fail();
          channel = p.channel;
          setPreview(p);
        })
        .catch(fail);
    }, 0);
    return () => {
      channel = '';
      ac.abort();
      window.clearTimeout(start);
      window.clearTimeout(timer);
      window.removeEventListener('message', receive);
      window.removeEventListener(libraryChangeEvent, stop);
      window.removeEventListener('anx:cloud-paused', stop);
      window.removeEventListener('storage', changed);
      dialog.close();
    };
  }, [sessionId, revision, position, viewIndex]);

  return (
    <dialog
      ref={modal}
      aria-label={title}
      onCancel={close}
      className="anx-panel m-auto h-[96dvh] max-h-[96dvh] w-[98vw] max-w-3xl overflow-hidden sm:h-[88dvh] rounded-2xl p-0 text-[var(--anx-on-surface)] shadow-xl backdrop:bg-black/40"
    >
      <div className="flex h-full flex-col gap-1 overflow-y-auto p-2 text-sm [overflow-wrap:anywhere] sm:gap-2 sm:p-3">
        <div className="flex shrink-0 items-center justify-between gap-2">
          <h2 className="truncate font-semibold">{title}</h2>
          <button
            type="button"
            title="关闭交互视图"
            onClick={close}
            className="grid size-11 shrink-0 place-items-center"
          >
            <X size={18} />
          </button>
        </div>
        {error ? <p role="alert">{error}</p> : !ready && <p role="status">正在加载交互视图…</p>}
        {preview && (
          <iframe
            ref={frame}
            title={title}
            sandbox="allow-scripts"
            referrerPolicy="no-referrer"
            allow="camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; payment 'none'; fullscreen 'none'"
            srcDoc={preview.document}
            className="min-h-24 w-full flex-1 border-0"
          />
        )}
        {error ? (
          <div className="overflow-auto">
            <p className="whitespace-pre-wrap">{text}</p>
            {sources}
          </div>
        ) : (
          (text || sources) && (
            <details className="max-h-[35%] shrink-0 overflow-auto">
              <summary className="cursor-pointer py-2">
                {sources ? '查看文字回复与出处' : '查看文字回复'}
              </summary>
              <p className="whitespace-pre-wrap">{text}</p>
              {sources}
            </details>
          )
        )}
        {!!draft && (
          <section className="shrink-0 rounded-xl bg-[var(--anx-surface)] p-2" aria-label="建议草稿">
            <p className="max-h-[min(7rem,18dvh)] overflow-auto whitespace-pre-wrap break-words">{draft}</p>
            <div className="mt-2 flex flex-wrap justify-end gap-3">
              <button type="button" className="min-h-11 px-2" onClick={() => setDraft('')}>
                取消
              </button>
              <button
                type="button"
                className="anx-save"
                onClick={() => {
                  close();
                  onDraft(draft);
                }}
              >
                填入草稿
              </button>
            </div>
          </section>
        )}
      </div>
    </dialog>
  );
}
