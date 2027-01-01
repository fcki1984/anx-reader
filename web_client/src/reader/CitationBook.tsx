import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { api, bookFileUrl, libraryStorageKey } from '../api/client';
import type { AiCitation, CloudBook } from '../api/types';
import { FoliateBridge } from './foliateBridge';
import { useKnownBookFile } from './bookFile';
import { frameStarted } from './OpeningStatus';
import { encodePdfPageCfi, extractPdfPageNumber, pdfReadingLocator } from './locators';
import type { PdfPreviewFocus } from './PdfReferencePreview';
import { notePassage } from './noteReference';
import { buildReaderFrameUrl, DEFAULT_READER_STYLE, toFoliateStylePayload } from './readerStyle';
import { onDemand } from '../components/onDemand';

const PdfReferencePreview = onDemand(() => import('./PdfReferencePreview').then((m) => m.default), 'PDF 原页');
const missing = '无法核对原书或版本已变化，仍可查看引文摘录。';

// Resolve the original separately from the active reader. Neither preview mounts
// a reading clock, is registered with the outbox, or updates a reference cursor.
export default function CitationBook({ citation, sha, pdfOnly, focus, onRead }: {
  citation: Pick<AiCitation, 'bookKey' | 'locator' | 'chapter' | 'excerpt'>;
  sha?: string;
  pdfOnly?: boolean;
  focus?: PdfPreviewFocus;
  onRead?: (cfi: string, book: CloudBook) => void;
}) {
  const navigate = useNavigate();
  const [library] = useState(() => libraryStorageKey('citation'));
  const [book, setBook] = useState<CloudBook>();
  const [target, setTarget] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const onPage = useCallback((page: number) => {
    setTarget(page === extractPdfPageNumber(citation.locator) ? pdfReadingLocator(citation.locator) : encodePdfPageCfi(page));
  }, [citation.locator]);
  useEffect(() => {
    let live = true;
    api
      .getBook(citation.bookKey)
      .then((source) => {
        if (!live || library !== libraryStorageKey('citation')) return;
        const format = source.format.toLowerCase();
        if (
          source.bookKey !== citation.bookKey ||
          (pdfOnly && format !== 'pdf') ||
          !source.hasFile ||
          source.isDeleted ||
          !source.fileSha256 ||
          (sha && source.fileSha256 !== sha) ||
          (source.bookKey.startsWith('md5:') &&
            source.fileMd5 &&
            source.bookKey !== 'md5:' + source.fileMd5.toLowerCase()) ||
          (format === 'pdf' ? !extractPdfPageNumber(citation.locator) : format !== 'epub' &&
            (!['mobi', 'azw3', 'fb2', 'fb2.zip', 'txt', 'md', 'markdown'].includes(format) || !citation.locator.startsWith('epubcfi(')))
        ) {
          setError(missing);
        } else setBook(source);
      })
      .catch(() => {
        if (live) setError(missing);
      });
    return () => {
      live = false;
    };
  }, [citation.bookKey, citation.locator, library, sha, pdfOnly]);

  async function read(button: HTMLButtonElement) {
    if (!book || !target || busy || library !== libraryStorageKey('citation')) return;
    setBusy(true);
    try {
      const current = await api.getBook(book.bookKey);
      if (!button.isConnected || library !== libraryStorageKey('citation')) return;
      if (
        current.isDeleted ||
        !current.hasFile ||
        current.bookKey !== book.bookKey ||
        current.fileSha256 !== book.fileSha256 ||
        current.format !== book.format ||
        current.filePath !== book.filePath
      ) {
        setError(missing);
        return;
      }
      if (onRead) return onRead(target, current);
      const params = new URLSearchParams({ cfi: target, sha: book.fileSha256! });
      navigate('/read/' + encodeURIComponent(book.bookKey) + '?' + params, {
        replace: !!history.state?.anxReaderLayer,
      });
    } catch {
      setError(missing);
    } finally {
      setBusy(false);
    }
  }

  if (error) return <p role="alert">{error}</p>;
  if (!book) return <p>正在读取原书…</p>;
  return (
    <>
      {book.format.toLowerCase() === 'pdf' ? (
        <div className="flex h-[50dvh] flex-col">
          <PdfReferencePreview
            book={book}
            passage={notePassage(book, {
              cfi: citation.locator,
              chapter: citation.chapter,
              content: citation.excerpt,
            })}
            focus={focus}
            onPage={onPage}
          />
        </div>
      ) : (
        <EpubCitation book={book} locator={citation.locator} onTarget={setTarget} onError={setError} />
      )}
      {target && (
        <button
          type="button"
          className="float-left p-2 font-semibold text-[var(--anx-primary)]"
          disabled={busy}
          onClick={(event) => void read(event.currentTarget)}
        >
          从这里继续读
        </button>
      )}
    </>
  );
}

export function EpubCitation({
  book,
  locator,
  source,
  onTarget,
  onError,
}: {
  book: CloudBook;
  locator: string;
  source?: { quote?: string; occurrence?: number; totalOccurrences?: number };
  onTarget: (cfi: string) => void;
  onError: (message: string) => void;
}) {
  const opening = useKnownBookFile(book);
  const frame = useRef<HTMLIFrameElement>(null);
  const bridge = useRef<FoliateBridge | null>(null);
  const [ready, setReady] = useState(false);
  const turn = useCallback(
    (forward: boolean) => {
      const reader = bridge.current;
      if (!reader) return;
      void (forward ? reader.nextPage() : reader.prevPage()).catch(() => {
        if (bridge.current === reader) onError(missing);
      });
    },
    [onError],
  );
  const [token] = useState(() => crypto.randomUUID?.() ?? Date.now() + '-' + Math.random());
  const [url] = useState(() =>
    buildReaderFrameUrl({
      frameToken: token,
      bookUrl: bookFileUrl(book),
      hostFile: true,
      initialCfi: locator,
      stylePayload: toFoliateStylePayload(
        { ...DEFAULT_READER_STYLE, maxColumnCount: 1 },
        { paper: '#fff', ink: '#222', reduceMotion: true },
      ),
    }),
  );
  useLayoutEffect(() => {
    let verified = false;
    const reader = new FoliateBridge(() => frame.current?.contentWindow ?? null, token, {
      onOpenBookFile: () => opening.take(book),
      onLoadEnd: ({ initialTarget }) => {
        if (source) {
          void reader.call<string | null>('resolveSearchPassage', {
            quote: source.quote, occurrence: source.occurrence, totalOccurrences: source.totalOccurrences,
          }).then((cfi) => {
            if (bridge.current !== reader) return;
            if (!cfi) return onError('未能核对这处文字在原书中的位置，仍可查看摘录。');
            verified = true;
            onTarget(cfi);
            setReady(true);
          }).catch(() => { if (bridge.current === reader) onError(missing); });
          return;
        }
        if (!initialTarget?.resolved || !initialTarget.cfi) {
          onError('未能打开引文章节，请核对原件版本。');
          return;
        }
        verified = true;
        onTarget(locator.startsWith('epubcfi(') ? locator : initialTarget.cfi);
        setReady(true);
      },
      onReadingPosition: (loc) => {
        if (verified && loc.cfi) onTarget(loc.cfi);
      },
      onKeyDown: ({ key }) => {
        if (key === 'Escape') {
          frame.current?.closest('dialog')?.dispatchEvent(new Event('cancel', { cancelable: true }));
        } else if (verified && (key === 'ArrowLeft' || key === 'ArrowRight' || key === ' ')) {
          turn(key !== 'ArrowLeft');
        }
      },
      onFrameError: () => onError(missing),
    });
    bridge.current = reader;
    return () => {
      reader.dispose();
      bridge.current = null;
    };
  }, [opening, locator, source, onError, onTarget, token, turn]);
  return (
    <>
      <iframe ref={frame} src={url} title="引文原书" className={'h-[44dvh] w-full border-0' + (!ready && source ? ' invisible absolute pointer-events-none' : '')}
        onLoad={(event) => { if (!frameStarted(event.currentTarget)) onError(missing); }} />
      <div className="flex items-center justify-between text-sm">
        <button type="button" className="shrink-0 p-2" disabled={!ready} onClick={() => turn(false)}>
          上一页
        </button>
        <span>{ready ? '请对照摘录核对原文' : '正在读取原书…'}</span>
        <button type="button" className="shrink-0 p-2" disabled={!ready} onClick={() => turn(true)}>
          下一页
        </button>
      </div>
    </>
  );
}
