import { useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { ChartNoAxesCombined, X } from 'lucide-react';
import { authChangeKey, libraryChangeEvent, requestJson } from '../api/client';

interface Props {
  sessionId: string;
  revision: number;
  position: number;
  view: unknown;
  onDraft: (text: string) => void;
}

type Preview = { document: string; channel: string };

// Session data can describe a view but never supplies an iframe URL or code.
export function ReadingVisualization(props: Props) {
  const view = props.view as Record<string, unknown> | null;
  if (!view || typeof view.title !== 'string' || typeof view.text !== 'string') return null;
  const { sessionId, revision, position } = props;
  return (
    <Card
      key={JSON.stringify([sessionId, revision, position])}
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
  title,
  text,
  available,
  onDraft,
}: Props & {
  title: string;
  text: string;
  available: boolean;
}) {
  const [open, setOpen] = useState(false);
  return (
    <div className="my-2 rounded-xl border border-[var(--anx-outline-variant)] p-3 text-sm">
      <div className="flex items-center gap-2 font-semibold">
        <ChartNoAxesCombined size={17} />
        {title}
      </div>
      {text && <p className="mt-1 whitespace-pre-wrap break-words">{text}</p>}
      {available && (
        <button type="button" className="mt-2 text-[var(--anx-primary)]" onClick={() => setOpen(true)}>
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
            title={title}
            text={text}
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
  title,
  text,
  close,
  onDraft,
}: Omit<Props, 'view'> & {
  title: string;
  text: string;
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
      if (e.key === authChangeKey) stop();
    };
    window.addEventListener(libraryChangeEvent, stop);
    window.addEventListener('storage', changed);
    const params = new URLSearchParams({
      sessionId,
      revision: String(revision),
      position: String(position),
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
          if (!p.channel || typeof p.document !== 'string' || p.document.length > 1024 * 1024) return fail();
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
      window.removeEventListener('storage', changed);
      dialog.close();
    };
  }, [sessionId, revision, position]);

  return (
    <dialog
      ref={modal}
      aria-label={title}
      onCancel={close}
      className="anx-panel m-auto h-[88dvh] w-[96vw] max-w-3xl overflow-hidden rounded-2xl p-0 text-[var(--anx-on-surface)] shadow-xl backdrop:bg-black/40"
    >
      <div className="flex h-full flex-col gap-2 p-3 text-sm">
        <div className="flex items-center justify-between gap-2">
          <h2 className="truncate font-semibold">{title}</h2>
          <button type="button" title="关闭交互视图" onClick={close} className="p-2">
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
            className="min-h-0 w-full flex-1 border-0"
          />
        )}
        {text &&
          (error ? (
            <p className="overflow-auto whitespace-pre-wrap break-words">{text}</p>
          ) : (
            <details className="max-h-[30%] overflow-auto">
              <summary className="cursor-pointer">查看文字回复</summary>
              <p className="whitespace-pre-wrap break-words">{text}</p>
            </details>
          ))}
        {!!draft && (
          <section className="rounded-xl bg-[var(--anx-surface)] p-2" aria-label="建议草稿">
            <p className="max-h-28 overflow-auto whitespace-pre-wrap break-words">{draft}</p>
            <div className="mt-2 flex justify-end gap-3">
              <button type="button" onClick={() => setDraft('')}>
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
