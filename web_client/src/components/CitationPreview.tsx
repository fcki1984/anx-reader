import { highlightedExcerpt, useSearchSource, isTextEdition } from './SearchSource';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { AiCitation } from '../api/types';
import {
  decodePdfSelectionAnchor, decodePdfRegionAnchor, encodePdfSelectionAnchor, encodePdfRegionAnchor, extractPdfPageNumber,
  legacyPdfPage, pdfReadingLocator,
} from '../reader/locators';
import { PdfOriginalPages } from '../reader/PdfOriginalPages';
import { pdfSearchTarget } from '../reader/pdfSearch';
import { onDemand } from './onDemand';

const CitationBook = onDemand(() => import('../reader/CitationBook').then((m) => m.default), '原书');

export function canOpenCitation(c: AiCitation, sourceFormat?: string) {
  if (!c.bookKey || !c.locator) return false;
  if (legacyPdfPage(c.locator)) {
    return (!sourceFormat || sourceFormat.toLowerCase() === 'pdf') && (!c.format || c.format.toLowerCase() === 'pdf');
  }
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

interface CitationProps {
  citation: AiCitation;
  onClose: () => void;
  currentBook?: string;
  sourceFormat?: string;
  sourceSha?: string;
  currentSha?: string | null;
  onContinue?: (item: AiCitation) => void;
}

export function CitationPreview(props: CitationProps) {
  const { citation, currentBook, currentSha } = props;
  const sourceSha = props.sourceSha ?? citation.fileSha256;
  if (citation.anchor && citation.entityKey && citation.fileSha256 && !citation.nativeRef &&
      (citation.format === 'epub' || isTextEdition(citation.format)) &&
      !(currentBook === citation.bookKey && sourceSha !== currentSha))
    return <IndexedCitation {...props} sourceSha={sourceSha} />;
  return <CitationDialog {...props} sourceSha={sourceSha} />;
}

function IndexedCitation(props: CitationProps) {
  const c = props.citation;
  const navigate = useNavigate();
  const source = useSearchSource({
    ...c, entityType: 'passage', entityKey: c.entityKey!, title: c.bookTitle, preview: c.excerpt,
    sectionIndex: c.sectionIndex ?? 0, sectionTotal: c.sectionTotal ?? 0, rank: 0,
    snippet: { pre: '', match: c.match ?? '', post: '' },
  }, c.match || c.excerpt, true);
  // A raw source already has a verified original-reader pane. Reuse its
  // position when leaving a different book instead of opening a second copy.
  const cross = isTextEdition(c.format) && !!props.currentBook && props.currentBook !== c.bookKey;
  return <CitationDialog {...props} source={source}
    currentBook={cross ? undefined : props.currentBook}
    onContinue={cross ? (item) => {
      const params = new URLSearchParams({ cfi: item.locator, sha: c.fileSha256! });
      navigate('/read/' + encodeURIComponent(c.bookKey) + '?' + params, { replace: !!history.state?.anxReaderLayer });
    } : props.onContinue} />;
}

function CitationDialog({
  citation: provided,
  currentBook,
  sourceFormat,
  sourceSha,
  currentSha,
  onClose,
  onContinue,
  source,
}: CitationProps & { source?: ReturnType<typeof useSearchSource> }) {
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
  const citation = source ? { ...provided, locator: source.locator ?? '' } : resolved ?? provided;
  const [original, setOriginal] = useState<AiCitation>();
  const edition = sourceSha ?? citation.fileSha256;
  const differentEdition = currentBook === citation.bookKey && !!edition && currentSha !== edition;
  const canOpen = canOpenCitation(citation, sourceFormat);
  const crossBook =
    currentBook &&
    citation.bookKey !== currentBook &&
    (!provided.nativeRef || resolved) &&
    canOpen;
  const pdf = (citation.format ?? sourceFormat)?.toLowerCase() === 'pdf' ||
    /^pdf-(sel|rect|page|dest):/.test(citation.locator);
  const match = pdf && citation.match ? pdfSearchTarget({
    preview: citation.excerpt, matchOffset: citation.matchOffset,
    snippet: { pre: '', match: citation.match, post: '' },
  }) : undefined;
  const citedPage = match && extractPdfPageNumber(citation.locator);
  const open = crossBook && original?.bookKey === citation.bookKey && original?.locator === citation.locator;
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
        {source?.before}
        <blockquote
          className={`my-4 select-text overflow-auto whitespace-pre-wrap break-words rounded-xl p-4 leading-relaxed ${open ? 'max-h-[15dvh]' : 'max-h-[50dvh]'}`}
          style={{ background: 'var(--anx-surface-container)' }}
        >
          {error || highlightedExcerpt(citation.excerpt, citation.match, citation.matchOffset) || (provided.nativeRef ? '正在核对原文…' : '这条引文没有保存原文片段。')}
        </blockquote>
        {source?.after}
        {differentEdition && <p className="text-sm">这条出处来自另一版本，无法在当前书中定位。</p>}
        {open && (
          <CitationBook citation={original!} sha={edition} pdfOnly={pdf}
            focus={match && citedPage ? { page: citedPage, text: match.text, source: match } : undefined} />
        )}
        <footer className="flex flex-wrap justify-end gap-4">
          {pdf && !crossBook && onContinue && !differentEdition && (!provided.nativeRef || resolved) &&
            canOpen && (
              <PdfOriginalPages bookKey={citation.bookKey} sha={edition ?? currentSha}
                locator={citation.locator} content={citation.excerpt} match={match}
                onRead={(locator, book) => {
                  onClose();
                  onContinue({ ...citation, locator, fileSha256: book.fileSha256! });
                }} />
            )}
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
            canOpen && (
              <button
                type="button"
                style={{ color: 'var(--anx-primary)' }}
                className="p-2 font-semibold"
                onClick={() => {
                  onClose();
                  onContinue(pdf ? { ...citation, locator: pdfReadingLocator(citation.locator) } : citation);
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
