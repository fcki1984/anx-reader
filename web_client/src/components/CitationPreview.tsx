import { api } from '../api/client';
import { useEffect, useRef, useState } from 'react';
import type { AiCitation } from '../api/types';

export function canOpenCitation(c: AiCitation) {
  return !!c.bookKey && !!c.locator && !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(c.locator);
}

export function CitationPreview({
  citation: provided,
  currentBook,
  onClose,
  onContinue,
}: {
  citation: AiCitation;
  onClose: () => void;
  currentBook?: string;
  onContinue?: (item: AiCitation) => void;
}) {
  const [lookup, setLookup] = useState<{ source: AiCitation; resolved?: AiCitation; error?: string }>();
  const { resolved, error } = lookup?.source === provided ? lookup : {};

  useEffect(() => {
    if (!provided.nativeRef) return;
    let active = true;
    api
      .resolveCitation(provided.nativeRef)
      .then((c) => {
        if (active) setLookup({ source: provided, resolved: c });
      })
      .catch((e) => {
        if (active) setLookup({ source: provided, error: e.message || '未能核对原文，请稍后再试。' });
      });
    return () => {
      active = false;
    };
  }, [provided]);
  const citation = resolved ?? provided;
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      aria-label="出处预览"
      onCancel={onClose}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
      className="m-auto w-[min(90vw,32rem)] rounded-2xl shadow-xl backdrop:bg-black/35"
      style={{ backgroundColor: 'var(--anx-surface)', color: 'var(--anx-on-surface)' }}
    >
      <article className="p-5">
        <h3 className="font-semibold">
          {citation.bookTitle} · {citation.chapter || '出处'}
        </h3>
        <blockquote
          className="my-4 max-h-[50dvh] select-text overflow-auto whitespace-pre-wrap break-words rounded-xl p-4 leading-relaxed"
          style={{ background: 'var(--anx-surface-container)' }}
        >
          {error || citation.excerpt || (provided.nativeRef ? '正在核对原文…' : '这条引文没有保存原文片段。')}
        </blockquote>
        <footer className="flex flex-wrap justify-end gap-4">
          <button type="button" className="p-2" onClick={onClose}>
            关闭
          </button>
          {onContinue &&
            (!provided.nativeRef || resolved) &&
            (!currentBook || citation.bookKey === currentBook) &&
            canOpenCitation(citation) && (
              <button
                type="button"
                style={{ color: 'var(--anx-primary)' }}
                className="p-2 font-semibold"
                onClick={() => {
                  onClose();
                  onContinue(citation);
                }}
              >
                从这里继续读
              </button>
            )}
        </footer>
      </article>
    </dialog>
  );
}
