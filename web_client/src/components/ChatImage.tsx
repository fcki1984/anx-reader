import type { ChatParts } from '../api/chatDraftParts';
import { useEffect, useRef, useState } from 'react';
import { Camera, ImagePlus, X } from 'lucide-react';
import type { CapturePage, PageSnapshot } from '../reader/pageCapture';
import { ReferenceDialog } from '../reader/ReferenceDialog';

export function useChatImage(scope: string, parts: ChatParts) {
  const [reading, setReading] = useState(false);
  const [warning, warn] = useState('');
  const token = useRef(0);
  useEffect(() => {
    token.current += 1;
    setReading(false);
    warn('');
    return () => {
      token.current += 1;
    };
  }, [scope]);
  const image = parts.value.image;
  // A fast reply can advance the revision before the browser fetches the
  // committed question's image. Keep the chosen bytes until history catches up.
  const [outgoing, setOutgoing] = useState<{ session: string; id: string; url: string }>();
  function sending(session: string, id: string) {
    if (image) setOutgoing({ session, id, url: image });
  }
  function preview(session: string, id: string) {
    return outgoing?.session === session && outgoing.id === id ? outgoing.url : undefined;
  }
  function settled(id: string) {
    setOutgoing((last) => (last?.id === id ? undefined : last));
  }
  const remove = () => {
    token.current += 1;
    parts.update({ image: undefined });
    setReading(false);
    warn('');
  };
  function select(file: File) {
    const sequence = ++token.current;
    if (file.size > 6 * 1024 * 1024 || !['image/png', 'image/jpeg', 'image/webp'].includes(file.type)) {
      setReading(false);
      warn('请选择不超过 6 MiB 的 PNG、JPEG 或 WebP 图片。');
      return;
    }
    const reader = new FileReader();
    setReading(true);
    warn('');
    reader.onloadend = () => {
      if (sequence !== token.current) return;
      setReading(false);
      if (reader.error || typeof reader.result !== 'string') {
        warn('图片无法读取，请重新选择。');
        return;
      }
      parts.update({ image: reader.result });
    };
    reader.readAsDataURL(file);
  }
  function attach(snapshot: PageSnapshot) {
    token.current += 1;
    setReading(false);
    warn('');
    parts.update({ image: snapshot.url });
  }
  return {
    image,
    upload: image?.split(',')[1],
    reading,
    warning,
    remove,
    select,
    attach,
    sending,
    preview,
    settled,
  };
}

export function ChatImage({
  draft,
  disabled,
  capturePage,
  pageKey,
}: {
  capturePage?: CapturePage;
  pageKey?: string;
  draft: ReturnType<typeof useChatImage>;
  disabled: boolean;
}) {
  const file = useRef<HTMLInputElement>(null);
  return (
    <>
      {capturePage && (
        <CaptureButton
          key={pageKey}
          capture={capturePage}
          disabled={disabled || draft.reading}
          replace={!!draft.image}
          onSelect={draft.attach}
        />
      )}
      <input
        ref={file}
        type="file"
        className="hidden"
        aria-label="选择对话附图"
        disabled={disabled}
        accept="image/png,image/jpeg,image/webp"
        onChange={(e) => {
          const f = e.currentTarget.files?.[0];
          e.currentTarget.value = '';
          if (f) {
            e.currentTarget.closest('.anx-chat-add')?.removeAttribute('open');
            draft.select(f);
          }
        }}
      />
      <button
        type="button"
        className="flex items-center gap-2 rounded-xl px-2 py-2"
        disabled={disabled || draft.reading}
        onClick={() => file.current?.click()}
      >
        <ImagePlus size={18} />
        {draft.image ? '替换附图' : '添加附图'}
      </button>
    </>
  );
}

export function AttachedImage({
  draft,
  disabled,
}: {
  draft: ReturnType<typeof useChatImage>;
  disabled: boolean;
}) {
  if (!draft.image) return null;
  return (
    <button
      type="button"
      aria-label="移除附图"
      title="移除附图"
      onClick={draft.remove}
      disabled={disabled}
      className="relative mx-1 shrink-0"
    >
      <img alt="待发送的图片" className="h-8 w-8 rounded-lg object-cover" src={draft.image} />
      <X
        className="absolute -end-1 -top-1 rounded-full"
        size={16}
        style={{ color: 'var(--anx-on-primary)', background: 'var(--anx-primary)' }}
      />
    </button>
  );
}

function CaptureButton({
  capture,
  disabled,
  replace,
  onSelect,
}: {
  capture: CapturePage;
  disabled: boolean;
  replace: boolean;
  onSelect: (snapshot: PageSnapshot) => void;
}) {
  const trigger = useRef<HTMLButtonElement>(null);
  const request = useRef<AbortController | null>(null);
  const [preview, setPreview] = useState<PageSnapshot | 'loading' | 'failed'>();
  useEffect(() => () => request.current?.abort(), []);
  const close = () => {
    // The preview is nested inside the add menu. Collapse it on every
    // dismissal so it cannot cover the resulting attachment or its remove button.
    trigger.current?.closest('.anx-chat-add')?.removeAttribute('open');
    request.current?.abort();
    setPreview(undefined);
  };
  const open = async () => {
    const controller = new AbortController();
    request.current = controller;
    setPreview('loading');
    try {
      const result = await capture(controller.signal);
      if (!controller.signal.aborted) setPreview(result);
    } catch {
      if (!controller.signal.aborted) setPreview('failed');
    }
  };
  return (
    <>
      <button
        type="button"
        className="grid h-11 w-11 shrink-0 place-items-center rounded-full"
        disabled={disabled}
        ref={trigger}
        title="截取当前页"
        aria-label="截取当前页"
        style={{ color: 'var(--anx-primary)', background: 'var(--anx-surface)' }}
        onClick={open}
      >
        <Camera size={21} />
      </button>
      {preview && (
        <ReferenceDialog title="当前页预览" onClose={close}>
          {preview === 'loading' ? (
            <p role="status">正在截取…</p>
          ) : preview === 'failed' ? (
            <p role="alert">无法截取这页。请等书页显示完整后重试，或手动添加图片。</p>
          ) : (
            <div className="min-h-0 overflow-auto">
              <img className="mx-auto max-h-[50dvh] object-contain" src={preview.url} alt="待确认的当前页" />
              <p className="my-2">{preview.description}</p>
            </div>
          )}
          <div className="mt-2 flex justify-end gap-3">
            <button type="button" className="rounded-xl px-3 py-2" onClick={close}>
              放弃
            </button>
            {typeof preview === 'object' && (
              <button
                type="button"
                disabled={disabled}
                className="rounded-xl bg-[var(--anx-primary)] px-3 py-2 text-[var(--anx-on-primary)]"
                onClick={() => {
                  onSelect(preview);
                  close();
                }}
              >
                {replace ? '替换附图' : '用作附图'}
              </button>
            )}
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}
