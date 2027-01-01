import { useEffect, useRef, useState, type ComponentProps } from 'react';
import { PasswordResponses, type PDFDocumentProxy } from 'pdfjs-dist/legacy/build/pdf.mjs';
import type { CloudBook } from '../api/types';
import type { NoteReference } from './noteReference';
import { decodePdfRegionAnchor, extractPdfPageNumber, pdfSourcePage } from './locators';
import { openPdfFile, PdfPageCanvas } from './PdfReaderView';

export type PdfPreviewFocus = NonNullable<ComponentProps<typeof PdfPageCanvas>['focusedMatch']>;

// Render only the cited PDF and its neighbours. Never mount a second reader,
// start a reading clock, or route a preview through the main progress queue.
export default function PdfReferencePreview({
  book,
  passage,
  focus,
  onPage,
}: {
  book: CloudBook;
  passage: NoteReference;
  focus?: PdfPreviewFocus;
  onPage?: (page: number) => void;
}) {
  const cited = extractPdfPageNumber(passage.cfi)!;
  const [page, setPage] = useState(cited);
  const [doc, setDoc] = useState<PDFDocumentProxy>();
  const [error, setError] = useState('');
  const [unlock, setUnlock] = useState<{ submit: (value: string) => void; wrong: boolean }>();
  const [zoom, setZoom] = useState(1);
  const password = useRef<HTMLInputElement>(null);
  function open() {
    if (!password.current || !unlock) return;
    unlock.submit(password.current.value);
    password.current.value = '';
    setUnlock(undefined);
  }
  const box = useRef<HTMLDivElement>(null);
  const [width, setWidth] = useState(320);
  const margins = useRef(new Map<string, number[]>());
  useEffect(() => {
    const observer = new ResizeObserver(([entry]) => setWidth(entry.contentRect.width));
    observer.observe(box.current!);
    return () => observer.disconnect();
  }, []);
  useEffect(() => {
    let live = true;
    const task = openPdfFile(book);
    task.onPassword = (submit: (value: string) => void, reason: number) => {
      if (live) setUnlock({ submit, wrong: reason === PasswordResponses.INCORRECT_PASSWORD });
    };
    void task.promise
      .then((pdf) => {
        if (!live) return;
        if (!pdfSourcePage(passage.cfi, pdf.numPages))
          setError('原页超出文档范围，请核对版本。');
        else setDoc(pdf);
      })
      .catch(() => {
        if (live) setError('暂时无法读取原页，仍可查看选文。');
      });
    return () => {
      live = false;
      void task.destroy();
    };
  }, [book, passage.cfi, cited]);

  useEffect(() => {
    if (box.current) box.current.scrollTop = box.current.scrollLeft = 0;
    if (doc) onPage?.(page);
  }, [doc, page, onPage]);

  const rect = decodePdfRegionAnchor(passage.cfi);
  return (
    <div ref={box} className="min-h-0 overflow-auto" onCopy={(e) => e.preventDefault()}>
      {error ||
        (unlock ? (
          <div>
            <label>
              {unlock.wrong ? '密码错误，请重试' : '此 PDF 需要密码'}
              <input
                ref={password}
                type="password"
                autoComplete="off"
                className="w-full border p-2"
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && !e.nativeEvent.isComposing) {
                    e.preventDefault();
                    open();
                  }
                }}
              />
            </label>
            <button type="button" className="p-2" onClick={open}>
              打开 PDF
            </button>
          </div>
        ) : !doc ? (
          '正在读取原页…'
        ) : (
          <>
            <div className="sticky left-0 top-0 z-20 flex flex-wrap items-center justify-between bg-[var(--anx-surface)]">
              <button type="button" className="p-2" disabled={page === 1} onClick={() => setPage(page - 1)}>
                上一页
              </button>
              <button type="button" className="p-2" title="回到出处页" onClick={() => setPage(cited)}>
                第 {page} / {doc.numPages} 页
              </button>
              <button
                type="button"
                className="p-2"
                disabled={page === doc.numPages}
                onClick={() => setPage(page + 1)}
              >
                下一页
              </button>
              <button type="button" className="p-2" onClick={() => setZoom(zoom === 1 ? 2 : 1)}>
                {zoom === 1 ? '放大' : '还原'}
              </button>
            </div>
            <div
              key={page}
              className="pointer-events-none relative mx-auto select-none"
              style={{ width: width * zoom - 32 }}
            >
              <PdfPageCanvas
                doc={doc}
                pageNumber={page}
                containerWidth={width * zoom}
                containerHeight={0}
                fit="fit-width"
                zoom={1}
                rotation={0}
                tone="normal"
                crop={{ crop: 'off', oddEven: false, left: 0, right: 0 }}
                parityMargins={margins.current}
                regionMode={false}
                pageRegionNotes={[]}
                pageTextNotes={[]}
                preview={passage}
                highlightedCfi={passage.cfi}
                searchHighlightQuery={focus?.page === page ? focus.text : ''}
                focusedMatch={focus?.page === page ? focus : undefined}
                speech={null}
                onTextSelected={() => {}}
                onRegionDrawn={() => {}}
                onRegionClick={() => {}}
              />
              {rect && page === cited && (
                <div
                  className="absolute border-2 border-amber-600 bg-amber-400/30"
                  data-pdf-preview-region=""
                  style={{
                    left: rect.left * 100 + '%',
                    top: rect.top * 100 + '%',
                    width: (rect.right - rect.left) * 100 + '%',
                    height: (rect.bottom - rect.top) * 100 + '%',
                  }}
                />
              )}
            </div>
          </>
        ))}
    </div>
  );
}
