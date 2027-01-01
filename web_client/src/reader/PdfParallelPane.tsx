import { useEffect, useImperativeHandle, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { ChevronDown, ChevronLeft, ChevronRight, X, ZoomIn, ZoomOut } from 'lucide-react';
import { PasswordResponses, PermissionFlag, type PDFDocumentProxy } from 'pdfjs-dist/legacy/build/pdf.mjs';
import { api } from '../api/client';
import { useAnxTheme } from '../theme/ThemeContext';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { draftVersion } from './AnnotationDrafts';
import { decodePdfRegionAnchor, decodePdfSelectionAnchor, encodePdfPageCfi, pdfSourcePage } from './locators';
import { notePassage, stagePassage } from './noteReference';
import { openPdfFile, PdfPageCanvas } from './PdfReaderView';
import { PdfSelectionMenu, type PdfTextSelectionPopup } from './PdfSelectionMenu';
import { usePdfCorrections } from './PdfOcr';
import { cacheScope, readCache } from './pdfOcrCache';
import { wholeOcr } from './pdfSearch';
import { clearPdfSelection, hasPdfSelection, pdfShortcutBlocked, usePdfArrows, usePdfWheel } from './pdfPageTap';
import { PageArrows } from './readerChrome';
import type { ReferenceProps } from './ReferencePane';
import { ReferenceDialog } from './ReferenceDialog';
import { referencePosition, sameEdition } from './referencePosition';
import { ThoughtThreadPanel } from './ThoughtThreadPanel';
import { usePaneSelection } from './usePaneSelection';
import { usePendingThoughts } from './usePendingThoughts';
import { useReadingMarks } from './useReadingMarks';
import { useThoughtActions } from './useThoughtActions';

const button = 'grid size-11 shrink-0 place-items-center rounded-full hover:bg-black/5 disabled:opacity-40';
const bar = 'flex shrink-0 items-center bg-[var(--anx-surface-container)] px-1 text-sm';

// A second PDF.js document owns only the visible page. It never mounts a
// reading clock, writes progress, acquires an OCR job, or handles global keys.
export function PdfParallelPane({
  book, fallback, inert, activeSelection, backRef, onClose, onActivity, onChange, onContinue, onOpenReference,
}: ReferenceProps) {
  const { bookKey } = book;
  const fileSha256 = book.fileSha256 || undefined;
  const [cursor] = useState(() => referencePosition(book));
  const [initial] = useState(() => cursor.read(fallback));
  const [doc, setDoc] = useState<PDFDocumentProxy>();
  const [allowCopy, setAllowCopy] = useState(false);
  const [unlock, setUnlock] = useState<{ submit: (value: string) => void; wrong: boolean }>();
  const [error, setError] = useState('');
  const [retry, setRetry] = useState(0);
  const [page, setPage] = useState(1);
  const [input, setInput] = useState('1');
  const [painted, setPainted] = useState(0);
  const [checking, setChecking] = useState(false);
  const [zoom, setZoom] = useState(1);
  const [wide, setWide] = useState(false);
  const viewport = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ width: 0, height: 0 });
  const margins = useRef(new Map<string, number[]>());
  const selectionBack = useRef<() => boolean>(null);
  const [selection, select] = useState<PdfTextSelectionPopup>();
  const [thought, setThought] = useState<PdfTextSelectionPopup>();
  const [share, setShare] = useState<string>();
  const [staged, setStaged] = useState(false);
  const client = useQueryClient();
  const { prefs } = useAnxTheme();
  const marks = useReadingMarks();
  const notesQuery = useQuery({ queryKey: ['bookNotes', bookKey], queryFn: () => api.listBookNotes(bookKey) });
  const notes = usePendingThoughts(notesQuery.data?.notes ?? [], bookKey);
  const actions = useThoughtActions(bookKey, notes, fileSha256);
  const regions = useMemo(() => notes.flatMap(note => {
    const rect = decodePdfRegionAnchor(note.cfi);
    return rect?.pageNumber === page ? [{ note, rect }] : [];
  }), [notes, page]);
  const textNotes = useMemo(() => notes.filter(note => {
    const anchor = decodePdfSelectionAnchor(note.cfi, doc?.numPages);
    return anchor && page >= anchor.startPage && page <= anchor.endPage;
  }), [notes, page, doc]);
  const corrections = usePdfCorrections(bookKey, fileSha256);
  const edit = corrections.data?.items.find(row => Number(row.id.split('/')[1]) === page);
  const recognized = corrections.data?.recognition?.pages.find(row => row.page === page);
  const revision = recognized && !recognized.partial && !recognized.empty && !wholeOcr(edit?.data)
    ? recognized.revision : undefined;
  const machine = useQuery({
    queryKey: ['reference-ocr', bookKey, fileSha256, page, revision],
    queryFn: () => readCache(cacheScope(book), page, revision!),
    enabled: !!revision, retry: false, gcTime: 0,
  });
  const source = JSON.stringify([edit?.revision ?? edit?.data, revision]);
  function closeSelection() {
    select(undefined);
    clearPdfSelection(viewport.current);
  }
  usePaneSelection(activeSelection, selection ? closeSelection : undefined);
  useEffect(() => { closeSelection(); }, [source]);
  useImperativeHandle(backRef, () => () => {
    if (share) setShare(undefined);
    else if (selection) {
      if (!selectionBack.current?.()) closeSelection();
    } else onClose();
  });
  useLayoutEffect(() => {
    const el = viewport.current!;
    const measure = () => setSize({ width: el.clientWidth, height: el.clientHeight });
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);
  useEffect(() => {
    let live = true;
    const task = openPdfFile(book);
    task.onPassword = (submit: (value: string) => void, reason: number) => {
      if (live) setUnlock({ submit, wrong: reason === PasswordResponses.INCORRECT_PASSWORD });
    };
    void task.promise.then(async pdf => {
      if (!live) return;
      const permissions = await pdf.getPermissions().catch(() => undefined);
      if (!live) return;
      setAllowCopy(permissions === null || permissions?.has(PermissionFlag.COPY) === true);
      const target = pdfSourcePage(initial, pdf.numPages);
      const start = target ? target
        : Math.max(1, Math.min(pdf.numPages, Math.round((book.readingPercentage || 0) * pdf.numPages)));
      setPage(start);
      setInput(String(start));
      setDoc(pdf);
    }).catch(() => {
      if (live) setError('暂时无法打开参考 PDF，请检查连接和原件版本。');
    });
    return () => {
      live = false;
      void task.destroy();
    };
  }, [book, initial, retry]);

  const total = doc?.numPages ?? 0;
  const ready = !!doc && painted === page;
  const chapter = '第 ' + page + ' 页';
  function go(target: number) {
    if (checking || !Number.isInteger(target) || target < 1 || target > total || target === page) {
      setInput(String(page));
      return;
    }
    closeSelection();
    viewport.current?.scrollTo(0, 0);
    setPage(target);
    setInput(String(target));
    onActivity?.();
    setError('');
  }
  const pages = useMemo(() => [page], [page]);
  const arrows = usePdfArrows(viewport, pages, ready && !inert);
  const step = (delta: number) => go(page + delta);
  usePdfWheel(viewport, ready && !selection && !inert, false, step, true);
  const turn = (delta: number) => {
    if (activeSelection?.current) return activeSelection.current();
    if (hasPdfSelection(viewport.current)) return closeSelection();
    step(delta);
  };
  const promote = async () => {
    if (!ready || checking) return;
    setChecking(true);
    try {
      const current = await api.getBook(bookKey);
      if (!sameEdition(book, current)) throw Error();
      if (viewport.current) onContinue(current, encodePdfPageCfi(page));
    } catch {
      setError('参考书已删除、原件有变化或暂时无法访问。请重新选择。');
    } finally {
      setChecking(false);
    }
  };

  return (
    <section aria-label="参考阅读" inert={inert} data-pdf-reference=""
      className="relative flex min-h-0 min-w-0 flex-1 flex-col border-[var(--anx-outline-variant)] border-t bg-[var(--anx-surface)] text-[var(--anx-on-surface)] min-[640px]:landscape:border-l min-[640px]:landscape:border-t-0 min-[900px]:border-l min-[900px]:border-t-0"
      onKeyDown={e => {
        if (e.key === 'Escape') return;
        e.stopPropagation();
        if (pdfShortcutBlocked(e.nativeEvent)) return;
        const delta = ['ArrowRight', 'PageDown'].includes(e.key) ? 1 :
          ['ArrowLeft', 'PageUp'].includes(e.key) ? -1 : 0;
        if (delta) { e.preventDefault(); turn(delta); }
      }}>
      <div className={bar} data-reader-toolbar="">
        <button type="button" className="flex h-11 min-w-0 flex-1 items-center px-1" title="更换参考书" onClick={onChange}>
          <span className="shrink-0 text-[var(--anx-primary)]">参考</span>
          <span className="ml-1 truncate">{book.title}</span><ChevronDown size={16} className="shrink-0" />
        </button>
        <button type="button" className={button} title="缩小参考页" disabled={zoom <= 1} onClick={() => setZoom(zoom - .25)}>
          <ZoomOut size={18} />
        </button>
        <button type="button" className={button} title="参考适宽/适页" onClick={() => { setWide(!wide); setZoom(1); }}>
          {zoom !== 1 ? Math.round(zoom * 100) + '%' : wide ? '适宽' : '适页'}
        </button>
        <button type="button" className={button} title="放大参考页" disabled={zoom >= 3} onClick={() => setZoom(zoom + .25)}>
          <ZoomIn size={18} />
        </button>
        <button type="button" className={button} title="结束并排阅读" onClick={onClose}><X size={19} /></button>
      </div>
      {error && <div role="alert" className="p-2 text-sm">{error}
        {!doc && <button type="button" className="ml-2 underline" onClick={() => { setError(''); setRetry(retry + 1); }}>重试</button>}
      </div>}
      {revision && machine.isError && <p role="alert">无法读取本页识别文字。<button onClick={() => void machine.refetch()}>重试</button></p>}
      <div className="relative flex min-h-0 flex-1">
        <div ref={viewport} data-pdf-viewport="" tabIndex={0} aria-label="参考 PDF 书页"
          className="relative min-h-0 min-w-0 flex-1 overflow-auto overscroll-contain px-4"
          onCopy={e => {
            if (e.target instanceof Element && e.target.closest('input,textarea,[contenteditable=true]')) return;
            if (!allowCopy) return e.preventDefault();
            if (selection && decodePdfRegionAnchor(selection.cfi)) {
              e.preventDefault();
              e.clipboardData.setData('text/plain', selection.text);
            }
          }}
          onPointerDown={e => {
            if (e.target instanceof Element && !e.target.closest('button,input,[data-pdf-selection]'))
              activeSelection?.current?.();
          }}>
          {unlock ? (
            <form className="mx-auto max-w-sm space-y-3 p-4" onSubmit={e => {
              e.preventDefault();
              const field = e.currentTarget.elements.namedItem('password') as HTMLInputElement;
              const value = field.value;
              field.value = '';
              setUnlock(undefined);
              unlock.submit(value);
            }}>
              <label>{unlock.wrong ? '密码错误，请重试' : '此 PDF 需要密码'}
                <input className="w-full border p-2" name="password" type="password" autoComplete="off" />
              </label>
              <button type="submit" className="p-2">打开参考 PDF</button>
            </form>
          ) : !doc ? !error && '正在读取参考 PDF…' : size.width > 0 && (
            <div className="mx-auto w-max" data-pdf-slot={page}>
              <PdfPageCanvas key={page} doc={doc} pageNumber={page}
                containerWidth={(size.width - 32) * zoom + 32} containerHeight={size.height * zoom}
                fit={wide ? 'fit-width' : 'fit-page'} zoom={1} rotation={0} tone="normal"
                crop={{ crop: 'off', oddEven: false, left: 0, right: 0 }} parityMargins={margins.current}
                regionMode={false} pageRegionNotes={regions} pageTextNotes={textNotes}
                speech={null} highlightedCfi={null} searchHighlightQuery=""
                edit={edit?.data} machine={machine.data} sourceRevision={source}
                pendingOcr={corrections.isPending || !!(revision && !machine.data)} ocrSelection={selection?.cfi}
                onPaint={(number, visible) => {
                  setPainted(visible ? number : 0);
                  if (visible) cursor.save(encodePdfPageCfi(number));
                }}
                onTextSelected={select} onRegionDrawn={() => {}}
                onRegionClick={note => setThought({ cfi: note.cfi, text: note.content, x: 0, y: 0, pageNumber: page })} />
            </div>
          )}
          {selection && (
            <PdfSelectionMenu key={JSON.stringify([selection.cfi, selection.text])} pane={viewport}
              bookKey={bookKey} fileSha256={fileSha256} selection={selection} marks={marks}
              allowCopy={allowCopy} labels={prefs.showActionLabels} backRef={selectionBack} close={closeSelection}
              mark={async (color, automatic) => {
                if (automatic && !notesQuery.isSuccess) throw Error('尚未核对已有笔记');
                if (automatic && notes.some(n => !n.isDeleted && n.cfi === selection.cfi)) return;
                await api.createNote(bookKey, {
                  fileSha256, type: marks.markType, cfi: selection.cfi, content: selection.text, chapter, color,
                }, notes);
                marks.rememberColor(color);
                if (!automatic) closeSelection();
                void client.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
              }}
              thought={() => { setThought(selection); closeSelection(); }}
              share={() => { setShare(selection.text); closeSelection(); }}
              stage={() => {
                stagePassage(notePassage(book, { cfi: selection.cfi, content: selection.text, chapter }));
                setStaged(true);
                closeSelection();
              }} />
          )}
        </div>
        {ready && <PageArrows sizes={arrows} label="参考页边 · " previousDisabled={page <= 1} nextDisabled={page >= total}
          onPrevious={() => turn(-1)} onNext={() => turn(1)} />}
      </div>
      {staged && <button type="button" className="p-1 text-sm" onClick={() => setStaged(false)}>选文已暂存，可在想法中添加出处 ×</button>}
      <form className={bar} data-reader-toolbar="" onSubmit={e => { e.preventDefault(); go(Number(input)); }}>
        <button type="button" className={button} title="参考上一页" disabled={page <= 1} onClick={() => turn(-1)}><ChevronLeft size={20} /></button>
        <input aria-label="参考页码" disabled={!doc || checking} type="number" min={1} max={total} value={input} inputMode="numeric"
          className="min-w-0 max-w-20 flex-1 border-b p-1 text-center" onChange={e => setInput(e.target.value)}
          onBlur={() => go(Number(input))} />
        <span className="whitespace-nowrap px-1">/ {total || '…'}</span>
        <button type="button" className={button} title="参考下一页" disabled={page >= total} onClick={() => turn(1)}><ChevronRight size={20} /></button>
        <button type="button" className="ml-auto shrink-0 p-2 text-[var(--anx-primary)] disabled:opacity-50"
          disabled={!ready || checking} onClick={promote}>从这里继续读</button>
      </form>
      {share && <ExcerptShareModal bookTitle={book.title} author={book.author} chapter={chapter}
        allowCopy={allowCopy} quote={share} onClose={() => setShare(undefined)} />}
      {thought && <ReferenceDialog title="参考书想法" onClose={() => setThought(undefined)}>
        <div className="h-[68dvh] min-h-0">
          <ThoughtThreadPanel bookKey={bookKey} version={draftVersion(book)} fileSha256={fileSha256}
            anchorCfi={thought.cfi} anchorQuote={thought.text} chapterTitle={chapter} notes={notes}
            onClose={() => setThought(undefined)} onOpenReference={onOpenReference}
            onJumpToCfi={cfi => {
              const target = pdfSourcePage(cfi, total);
              if (target) { setThought(undefined); go(target); }
            }}
            {...actions} />
        </div>
      </ReferenceDialog>}
    </section>
  );
}
