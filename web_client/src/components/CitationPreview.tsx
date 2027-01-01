import { api } from '../api/client';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { AiCitation } from '../api/types';
import {
  decodePdfSelectionAnchor, decodePdfRegionAnchor, encodePdfSelectionAnchor, encodePdfRegionAnchor,
} from '../reader/locators';
import { onDemand } from './onDemand';

const CitationBook = onDemand(() => import('../reader/CitationBook').then((m) => m.default), '原书');

export function canOpenCitation(c: AiCitation) {
  if (!c.bookKey || !c.locator) return false;
  const selection = decodePdfSelectionAnchor(c.locator);
  if (selection) return encodePdfSelectionAnchor(selection) === c.locator;
  const area = decodePdfRegionAnchor(c.locator);
  if (area) return encodePdfRegionAnchor(area) === c.locator;
  return (
    c.locator === c.locator.trim() &&
    !/[\r\n\t\\]/.test(c.locator) &&
    !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(c.locator)
  );
}

export function CitationPreview({
  citation: provided,
  currentBook,
  sourceSha,
  currentSha,
  onClose,
  onContinue,
}: {
  citation: AiCitation;
  onClose: () => void;
  currentBook?: string;
  sourceSha?: string;
  currentSha?: string | null;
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
  const [original, setOriginal] = useState<AiCitation>();
  const differentEdition = currentBook === citation.bookKey && !!sourceSha && currentSha !== sourceSha;
  const crossBook =
    currentBook &&
    citation.bookKey !== currentBook &&
    (!provided.nativeRef || resolved) &&
    canOpenCitation(citation);
  const open = crossBook && original === citation;
  const ref = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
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
      className={`m-auto rounded-2xl shadow-xl backdrop:bg-black/35 ${open ? 'w-[min(94vw,48rem)]' : 'w-[min(90vw,32rem)]'}`}
      style={{ backgroundColor: 'var(--anx-surface)', color: 'var(--anx-on-surface)' }}
    >
      <article className="p-5">
        <h3 className="font-semibold">
          {citation.bookTitle} · {citation.chapter || '出处'}
        </h3>
        <blockquote
          className={`my-4 select-text overflow-auto whitespace-pre-wrap break-words rounded-xl p-4 leading-relaxed ${open ? 'max-h-[15dvh]' : 'max-h-[50dvh]'}`}
          style={{ background: 'var(--anx-surface-container)' }}
        >
          {error || citation.excerpt || (provided.nativeRef ? '正在核对原文…' : '这条引文没有保存原文片段。')}
        </blockquote>
        {differentEdition && <p className="text-sm">这条出处来自另一版本，无法在当前书中定位。</p>}
        {open && (
          <CitationBook citation={citation} sha={sourceSha} />
        )}
        <footer className="flex flex-wrap justify-end gap-4">
          {crossBook && !open && (
            <button
              type="button"
              className="p-2 font-semibold text-[var(--anx-primary)]"
              onClick={() => setOriginal(citation)}
            >
              打开原书核对
            </button>
          )}
          <button type="button" className="p-2" onClick={onClose}>
            关闭
          </button>
          {onContinue && !differentEdition &&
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
