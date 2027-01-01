import { ChapterList } from './ChapterList';
import { ReadingRulesPanel } from './ReadingRulesPanel';
import { EpubSelectionMenu, selectionPanel, selectionPosition } from './EpubSelectionMenu';
import { useThoughtActions } from './useThoughtActions';
import { ThoughtThreadPanel } from './ThoughtThreadPanel';
import { draftVersion } from './AnnotationDrafts';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { MarkSwatches } from './MarkSwatches';
import { useReadingMarks } from './useReadingMarks';
import { EpubEdge } from './readerChrome';
import { acceptsPageKey, useEpubNavigation } from './useEpubNavigation';
import './epubNavigation.css';
import { ReadingInfoBars } from './ReadingInfo';
import { useImperativeHandle, type Ref, type RefObject, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { ChevronDown, ChevronLeft, ChevronRight, List, Search, X } from 'lucide-react';
import { api, bookFileUrl, libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { usePendingThoughts } from './usePendingThoughts';
import { toFoliateAnnotations, useEpubAnnotations } from './useEpubAnnotations';
import { ReferenceDialog } from './ReferenceDialog';
import { ThoughtReference, type OpenReference } from './ThoughtReference';
import { parseReference, notePassage, stagePassage, type NoteReference } from './noteReference';
import { useAnxTheme } from '../theme/ThemeContext';
import { useReaderRules } from './useReaderRules';
import { useKnownBookFile } from './bookFile';
import { frameStarted, OpeningStatus } from './OpeningStatus';
import { outlineTree, type Outline } from './epubOutline';
import { useBookOutline } from './useBookOutline';
import { useEpubLocation } from './useEpubLocation';
import {
  FoliateBridge,
  type SearchResultPayload,
  type SelectionPayload,
  type SelectionBounds,
  type TocItem,
} from './foliateBridge';
import { buildReaderFrameUrl, paneColumnCount, toFoliateStylePayload, type ReaderStyleConfig } from './readerStyle';
import { onDemand } from '../components/onDemand';
import { useEpubStyle } from './useEpubStyle';
import { useReaderFont } from './useReaderFont';
import { availableReference, referencePair, referencePosition, sameEdition } from './referencePosition';

const ComicParallelPane = onDemand(() => import('./ComicReaderView').then(m => m.ComicParallelPane), '参考漫画');
const PdfParallelPane = onDemand(() => import('./PdfParallelPane').then(m => m.PdfParallelPane), '参考 PDF');

const control = 'grid size-11 shrink-0 place-items-center rounded-full hover:bg-black/5 disabled:opacity-40';
const row = 'w-full rounded-xl p-3 text-left hover:bg-black/5 disabled:opacity-60';
const unavailable = '参考书已删除、原件有变化或暂时无法访问。请重新选择。';

export function useReferencePicker(main: CloudBook, paired: boolean, open: (book: CloudBook) => void) {
  const [choosing, choose] = useState(false);
  const [failure, setFailure] = useState('');
  const [pair] = useState(() => referencePair(main));
  const pending = useRef(0);
  useEffect(() => () => { pending.current++; }, []);
  const change = () => {
    pending.current++;
    setFailure('');
    choose(true);
  };
  const pick = (book: CloudBook) => {
    choose(false);
    pair.save(book);
    open(book);
  };
  const compare = async () => {
    const saved = !paired && pair.read();
    if (!saved) return change();
    const id = ++pending.current;
    try {
      const current = await api.getBook(saved.bookKey);
      if (id !== pending.current) return;
      if (!sameEdition(saved, current)) throw Error();
      open(current);
    } catch {
      if (id !== pending.current) return;
      setFailure(unavailable);
      choose(true);
    }
  };
  const close = () => choose(false);
  return { choosing, close, compare, change, picker: choosing && (
    <ReferencePicker current={main} onClose={close} onPick={pick} failure={failure} />
  ) };
}

export function ReferencePicker({
  current,
  failure = '',
  onPick,
  onClose,
}: {
  current: CloudBook;
  failure?: string;
  onPick: (book: CloudBook) => void;
  onClose: () => void;
}) {
  const [query, setQuery] = useState('');
  const [error, setError] = useState(failure);
  const [busy, setBusy] = useState(false);
  const books = useQuery({
    queryKey: ['books', 'reference', libraryStorageKey('readable')],
    queryFn: () => api.listBooks(),
  });
  const matches = books.data?.books.filter(
    (b) =>
      b.bookKey !== current.bookKey &&
      availableReference(b) &&
      (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const pick = async (button: HTMLButtonElement, book: CloudBook) => {
    setBusy(true);
    try {
      const latest = await api.getBook(book.bookKey);
      if (!sameEdition(book, latest)) throw Error();
      if (button.isConnected) onPick(latest);
    } catch {
      setError(unavailable);
    } finally {
      setBusy(false);
    }
  };
  return (
    <ReferenceDialog title="并排阅读" onClose={onClose}>
      <p className="mb-3 opacity-80">参考位置随云库单独保存。选择“从这里继续读”才会更新阅读进度。</p>
      {error && <p role="alert">{error}</p>}
      <button
        className={row + ' bg-[var(--anx-primary-container)]'}
        disabled={busy}
        onClick={(e) => void pick(e.currentTarget, current)}
      >
        对照本书<span className="block truncate opacity-75">{current.title}</span>
      </button>
      <input
        type="search"
        value={query}
        placeholder="按书名或作者查找电子书、PDF 或漫画"
        className="my-3 rounded-xl border p-3"
        onChange={(e) => setQuery(e.target.value)}
      />
      <div className="min-h-0 overflow-auto">
        {books.isLoading
          ? '正在查找…'
          : books.isError
            ? '暂时无法读取书架。'
            : !matches?.length
              ? '没有匹配的其他电子书、PDF 或漫画。'
              : matches.map((book) => (
                  <button
                    key={book.bookKey}
                    className={row}
                    disabled={busy}
                    onClick={(e) => void pick(e.currentTarget, book)}
                  >
                    {book.title}
                    <span className="block truncate opacity-75">{book.format.toUpperCase()} · {book.author}</span>
                  </button>
                ))}
      </div>
    </ReferenceDialog>
  );
}

export type ReferenceProps = {
  inert?: boolean;
  book: CloudBook;
  passage?: NoteReference;
  onOpenReference: OpenReference;
  fallback: string;
  cfg?: ReaderStyleConfig;
  fontUrl?: string;
  // Same edition: null explicitly restores the publisher's table of contents.
  // Other books and standalone previews read their own saved outline.
  sharedOutline?: Outline | null;
  onActivity?: () => void;
  onChange: () => void;
  onBack: () => void;
  backRef: Ref<() => void>;
  activeSelection?: RefObject<(() => void) | null>;
  onClose: () => void;
  onContinue: (current: CloudBook, cfi: string) => void;
};

type StyledReference = ReferenceProps & { cfg: ReaderStyleConfig; fontUrl: string };

export function ReferencePane(props: ReferenceProps) {
  if (props.book.format.toLowerCase() === 'cbz') return <ComicParallelPane {...props} />;
  if (props.book.format.toLowerCase() === 'pdf') return <PdfParallelPane {...props} />;
  if (!props.cfg) return <TextBesidePdf {...props} />;
  return <TextReference {...props} cfg={props.cfg} fontUrl={props.fontUrl ?? ''} />;
}

function TextBesidePdf(props: ReferenceProps) {
  const style = useEpubStyle();
  const { cfg } = style;
  const font = useReaderFont(cfg.fontName, cfg.fontPath, style.fontOptions, style.fontLoading, style.reloadFonts);
  const paired = useMemo(() => ({
    ...cfg, maxColumnCount: paneColumnCount(cfg.maxColumnCount, true), fontName: font.name, fontPath: font.path,
  }), [cfg, font.name, font.path]);
  return <TextReference {...props} cfg={paired} fontUrl={font.url} />;
}

function TextReference(props: StyledReference) {
  const [revision, setRevision] = useState(0);
  // The pane is keyed by edition and source. Keep its own deliberate location
  // across rule reloads even while a reference cursor is still being saved.
  const anchor = useRef('');
  const replacements = useReaderRules(props.book.bookKey);
  const retry = () => setRevision((v) => v + 1);
  const [started, setStarted] = useState(replacements.ready);
  useLayoutEffect(() => { if (replacements.ready) setStarted(true); }, [replacements.ready]);
  if (!started) return (
    <section className="relative min-h-0 min-w-0 flex-1">
      <OpeningStatus stage="正在读取参考书替换规则…" retry={() => void replacements.retry()}
        exit={{ label: '关闭参考书', leave: props.onClose }} />
    </section>
  );
  return (
    <ReferenceReader
      key={JSON.stringify([replacements.signature, revision])}
      {...props}
      anchor={anchor}
      replacements={replacements}
      retry={retry}
    />
  );
}

function ReferenceReader({
  anchor,
  retry,
  sharedOutline,
  inert,
  book,
  passage: initialPassage,
  onOpenReference,
  fallback,
  cfg,
  fontUrl,
  replacements,
  onActivity,
  onChange,
  onBack,
  backRef,
  activeSelection,
  onClose,
  onContinue,
}: StyledReference & {
  anchor: RefObject<string>;
  replacements: ReturnType<typeof useReaderRules>;
  retry: () => void;
}) {
  const fileSha256 = book.fileSha256 || undefined;
  const opening = useKnownBookFile(book);
  const { rules } = replacements;
  const openingFont = useRef({ fontName: cfg.fontName, fontPath: fontUrl });
  openingFont.current = { fontName: cfg.fontName, fontPath: fontUrl };
  const [stage, setStage] = useState('正在打开参考书…');
  const [passage] = useState(() => (anchor.current ? undefined : initialPassage));
  const frame = useRef<HTMLIFrameElement>(null);
  const bridge = useRef<FoliateBridge | null>(null);
  const [footnote, setFootnote] = useState(false);
  const [ready, setReady] = useState(false);
  const [error, setError] = useState('');
  const [checking, setChecking] = useState(false);
  const [toc, setToc] = useState<TocItem[]>([]);
  const client = useQueryClient();
  const [selection, setSelection] = useState<SelectionPayload>();
  const [thought, setThought] = useState<SelectionPayload>();
  const [share, setShare] = useState<string>();
  const [replacement, setReplacement] = useState<string>();
  const [selectedId, setSelectedId] = useState<string>();
  const [markPosition, setMarkPosition] = useState<SelectionBounds>();
  const selectionBack = useRef<() => boolean>(null);
  const marks = useReadingMarks();
  const [staged, setStaged] = useState(false);
  const [verified, setVerified] = useState(!passage);
  const bookNotes = useQuery({
    queryKey: ['bookNotes', book.bookKey],
    queryFn: () => api.listBookNotes(book.bookKey),
  });
  const allNotes = usePendingThoughts(bookNotes.data?.notes ?? [], book.bookKey);
  const notes = useMemo(() => allNotes.filter((n) => n.type !== 'bookmark'), [allNotes]);
  const thoughtActions = useThoughtActions(book.bookKey, notes, fileSha256);
  const notesRef = useEpubAnnotations(bridge, ready, notes);
  const selected = notes.find((n) => n.noteKey === selectedId);
  const markType =
    selected?.type === 'highlight' || selected?.type === 'underline' ? selected.type : marks.markType;
  const markColor = selected?.color?.replace(/^#/, '').toUpperCase() || marks.color;
  const [dialog, setDialog] = useState<'toc' | 'search'>();
  const nav = useEpubNavigation({
    bridge, swap: cfg.swapPageTurnArea, reference: true,
    locked: !!(!ready || dialog || selected || selection || thought || share || replacement),
    blocked: !ready || !!inert || footnote,
    activeSelection,
    dismissSelection: selection || selected ? closeMark : undefined,
  });
  useImperativeHandle(backRef, () => () => {
    if (selection || selected) {
      if (!selectionBack.current?.()) closeMark();
    } else if (footnote) {
      setFootnote(false);
      void bridge.current?.call('closeFootNote');
    } else if (nav.word) nav.clearWord();
    else if (nav.visible) nav.hide();
    else onClose();
  });
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<SearchResultPayload[]>();
  const [searching, setSearching] = useState(false);
  const { tokens, prefs, reduceMotion } = useAnxTheme();
  const style = useMemo(
    () =>
      toFoliateStylePayload(cfg, {
        fontUrl,
        paper: tokens.paper,
        ink: tokens.ink,
        reduceMotion,
        isDark: tokens.isDark,
        eInk: prefs.eInk,
      }),
    [cfg, fontUrl, tokens.paper, tokens.ink, reduceMotion, tokens.isDark, prefs.eInk],
  );
  const [source] = useState(() => {
    const token = crypto.randomUUID?.() ?? Date.now() + '-' + Math.random();
    const cursor = referencePosition(book);
    const initialCfi = passage?.cfi || anchor.current || cursor.read(fallback);
    const url = buildReaderFrameUrl({
      bookUrl: bookFileUrl(book),
      hostFile: true,
      replaceText: replacements.replaceText,
      bionicReading: cfg.bionicReading,
      initialCfi,
      frameToken: token,
      stylePayload: { ...style, customCSS: '', fontPath: '' },
    });
    return { token, url, cursor, initialCfi };
  });

  const [bookOutline] = useBookOutline(book);
  const outline = sharedOutline === undefined ? bookOutline : sharedOutline ?? undefined;
  const [location, relocate] = useEpubLocation(bridge, ready, outline, setError);
  const checkingPassage = useRef(!!passage);
  useLayoutEffect(() => {
    const reader = new FoliateBridge(() => frame.current?.contentWindow ?? null, source.token, {
      ...nav.events,
      onOpenBookFile: async () => {
        const result = await opening.take(book, () => openingFont.current);
        return result.file && !passage ? { ...result, pageAnchor: true } : result;
      },
      onOpeningStage: setStage,
      onLoadEnd: ({ initialTarget }) => {
        if (passage) {
          // Keep the quote out of request URLs. Reject a stale range even when
          // Foliate could navigate to a different passage at the same address.
          void reader
            .call<boolean>('showBookPassage', passage.cfi, passage.content)
            .catch(() => false)
            .then((matched) => {
              if (bridge.current !== reader) return;
              checkingPassage.current = false;
              if (matched) {
                anchor.current = passage.cfi;
                source.cursor.save(passage.cfi);
                setVerified(true);
              } else {
                setError('未能核对这段原文，请检查出处或原件版本。');
              }
            });
        } else if (initialTarget?.resolved) {
          anchor.current = source.initialCfi;
        }
        setReady(true);
      },
      onFrameError: ({ message }) => { opening.drop(); setError(message); },
      onRelocated: (loc) => {
        // A passive relocation is not proof of a quoted passage. A failed
        // verification must still be checked after a rule reload.
        if (!passage) anchor.current ||= loc.cfi;
        relocate(loc);
      },
      onReadingPosition: (loc) => {
        if (checkingPassage.current || !loc.cfi) return;
        // Only deliberate navigation refreshes the main visit. A passive
        // reflow or initial reference restore must not keep the clock alive.
        onActivity?.();
        setVerified(true);
        anchor.current = loc.cfi;
        source.cursor.save(loc.cfi);
      },
      onRenderAnnotations: () => {
        void reader.renderAnnotations(toFoliateAnnotations(notesRef.current)).catch(() => {});
      },
      onAnnotationClick: (ann, pos) => {
        const note = notesRef.current.find(
          (n) =>
            !n.isDeleted &&
            (ann.id ? n.noteKey === ann.id : n.cfi === (ann.value || ann.cfi) && (ann.value || n.isThought)),
        );
        if (!note) return;
        setMarkPosition(pos);
        setSelectedId(note.noteKey);
        setSelection(undefined);
      },
      onSelectionCleared: () => setSelection(undefined),
      onSelectionEnd: (sel) => {
        if (!sel.text?.trim()) return;
        setSelectedId(undefined);
        setSelection(sel);
      },

      onSetToc: setToc,
      onFootnote: setFootnote,
      onReplaceChapterText: replacements.edit,
      onKeyDown: ({ key }) => {
        if (key === 'Escape') onBack();
        else nav.keyDown(key);
      },
      onSearch: (item) => {
        if (item.subitems?.length) setResults((old) => [...(old ?? []), item]);
        if (item.process === 1) setSearching(false);
      },
    });
    bridge.current = reader;
    return () => {
      bridge.current = null;
      reader.dispose();
    };
  }, [source, opening, book.bookKey, onBack, notesRef, passage, onActivity, anchor, relocate]);

  useEffect(() => {
    if (!ready) return;
    void bridge.current?.changeStyle(style).catch(() => {});
    void bridge.current?.readingFeatures({ convertChineseMode: cfg.convertChineseMode, bionicReadingMode: cfg.bionicReading }).catch(() => {});
  }, [ready, style, cfg.convertChineseMode, cfg.bionicReading]);

  function closeMark() {
    setSelection(undefined);
    setSelectedId(undefined);
    void bridge.current?.clearSelection().catch(() => {});
  }
  const mark = async (color?: string) => {
    if (!selected) return;
    try {
      if (color) {
        await thoughtActions.onRecolorMark(selected, color);
      } else {
        await thoughtActions.onDeleteThought(selected.noteKey, selected.serverSeq);
      }
      closeMark();
    } catch {
      setError('暂时无法保存参考书批注。');
    }
  };

  const promote = async () => {
    const target = anchor.current;
    if (!target || checking) return;
    setChecking(true);
    try {
      const latest = await api.getBook(book.bookKey);
      if (!sameEdition(book, latest)) throw Error();
      if (frame.current) onContinue(latest, target);
    } catch {
      setError(unavailable);
    } finally {
      setChecking(false);
    }
  };
  const chapterRows = useMemo(() => {
    const flatten = (items: TocItem[]): TocItem[] => items.flatMap((i) => [i, ...flatten(i.subitems ?? [])]);
    return flatten(outline ? outlineTree(outline.rows) : toc);
  }, [outline, toc]);
  const search = async () => {
    if (!query.trim() || !bridge.current) return;
    setResults([]);
    setSearching(true);
    try {
      await bridge.current.clearSearch();
      await bridge.current?.search(query.trim());
    } catch {
      setSearching(false);
      setError('参考书搜索失败，请重试。');
    }
  };
  return (
    <section
      {...nav.rootProps}
      aria-label="参考阅读"
      inert={inert}
      className="relative flex min-h-0 min-w-0 flex-1 flex-col border-[var(--anx-outline-variant)] border-t min-[640px]:landscape:border-l min-[640px]:landscape:border-t-0 min-[900px]:border-l min-[900px]:border-t-0"
      onKeyDown={(e) => {
        if (e.key === 'Escape') return;
        e.stopPropagation();
        if (acceptsPageKey(e.nativeEvent) && nav.keyDown(e.key)) e.preventDefault();
      }}
    >
      {nav.reveal}
      {nav.visible && <div {...nav.toolbarProps} className="absolute inset-x-0 top-0 z-20 flex h-12 items-center bg-[var(--anx-surface-container)] px-1 text-sm text-[var(--anx-on-surface)]">
        <button className="flex h-12 min-w-0 flex-1 items-center px-1" title="更换参考书" onClick={onChange}>
          <span className="shrink-0 text-[var(--anx-primary)]">参考</span>
          <span className="ml-1 truncate">{book.title}</span>
          <ChevronDown size={16} className="shrink-0" />
        </button>
        <button className={control} title="参考目录" disabled={!ready} onClick={() => setDialog('toc')}>
          <List size={19} />
        </button>
        <button className={control} title="搜索参考书" disabled={!ready} onClick={() => setDialog('search')}>
          <Search size={19} />
        </button>
        <button className={control} title="结束并排阅读" onClick={onClose}>
          <X size={19} />
        </button>
      </div>}
      {ready && (error || marks.error) && (
        <div role="alert" className="absolute inset-x-0 top-12 z-20 bg-[var(--anx-surface-container)] p-2 text-sm">
          {error || marks.error}
        </div>
      )}
      <div className="relative min-h-0 flex-1" style={{ color: String(style.fontColor) }}>
        {!ready && <OpeningStatus stage={stage} error={error} retry={retry}
          exit={{ label: '关闭参考书', leave: onClose }} />}
        <iframe
          ref={frame}
          data-epub-controls
          data-parallel
          src={source.url}
          onLoad={(event) => {
            if (!frameStarted(event.currentTarget)) {
              opening.drop();
              setError('未能加载阅读器，请检查连接后重试。');
            }
          }}
          title={'参考 · ' + book.title}
          className="h-full w-full border-0"
        />
        {ready && !footnote && !selection && !selected && (
          <EpubEdge pointerRef={nav.pointer} />
        )}
        {ready && <ReadingInfoBars info={cfg.readingInfo} location={location} title={book.title} />}
      </div>
      {nav.visible && <div {...nav.toolbarProps} className="absolute inset-x-0 bottom-0 z-20 flex min-h-12 items-center gap-1 bg-[var(--anx-surface-container)] px-1 text-sm text-[var(--anx-on-surface)]">
        <button
          className={control}
          title={nav.rtl ? '参考下一页' : '参考上一页'}
          disabled={!ready}
          onClick={nav.rtl ? nav.next : nav.prev}
        >
          <ChevronLeft size={20} />
        </button>
        <span className="truncate">{location?.chapterTitle}</span>
        {location && <span className="shrink-0 text-xs">{Math.round(location.percentage * 100)}%</span>}
        <button
          className={control}
          title={nav.rtl ? '参考上一页' : '参考下一页'}
          disabled={!ready}
          onClick={nav.rtl ? nav.prev : nav.next}
        >
          <ChevronRight size={20} />
        </button>
        <button
          className="ml-auto shrink-0 p-2 text-[var(--anx-primary)] disabled:opacity-50"
          disabled={!ready || !verified || !location?.cfi || checking}
          onClick={promote}
        >
          从这里继续读
        </button>
      </div>}
      {staged && (
        <button
          className="absolute bottom-12 right-1 rounded-xl bg-[var(--anx-surface)] p-2 text-sm"
          onClick={() => setStaged(false)}
        >
          选文已暂存，可在想法中添加出处 ×
        </button>
      )}
      {selection && (
        <EpubSelectionMenu
          key={JSON.stringify([selection.cfi, selection.text, selection.footnote])}
          reference
          backRef={selectionBack}
          original={selection}
          fileSha256={book.fileSha256}
          bookKey={book.bookKey}
          bridge={bridge.current}
          rules={rules}
          labels={prefs.showActionLabels}
          marks={marks}
          close={closeMark}
          mark={async ({ cfi, text }, color, automatic) => {
            if (automatic && !bookNotes.isSuccess) throw Error('尚未核对已有笔记');
            if (automatic && notes.some((n) => !n.isDeleted && n.cfi === cfi)) return;
            await api.createNote(book.bookKey, {
              fileSha256,
              type: marks.markType, cfi, content: text, chapter: location?.chapterTitle ?? '', color,
            }, notes);
            marks.rememberColor(color);
            if (!automatic) closeMark();
            void client.invalidateQueries({ queryKey: ['bookNotes', book.bookKey] });
          }}
          replace={!verified ? undefined : ({ text }) => {
            setReplacement(text);
            closeMark();
          }}
          share={({ text }) => {
            setShare(text);
            closeMark();
          }}
          thought={(value) => {
            setThought(value);
            closeMark();
          }}
          stage={({ cfi, text }) => {
            stagePassage(notePassage(book, { cfi, content: text, chapter: location?.chapterTitle ?? '' }));
            closeMark();
            setStaged(true);
          }}
        />
      )}
      {replacement && (
        <ReferenceDialog title="参考书替换规则" onClose={() => setReplacement(undefined)}>
          <div className="overflow-auto">
            <ReadingRulesPanel
              replacementsOnly
              bookKey={book.bookKey}
              bridge={bridge.current}
              selection={replacement}
            />
          </div>
        </ReferenceDialog>
      )}
      {share && (
        <ExcerptShareModal
          bookTitle={book.title}
          author={book.author}
          chapter={location?.chapterTitle ?? ''}
          quote={share}
          onClose={() => setShare(undefined)}
        />
      )}
      {thought && (
        <ReferenceDialog title="参考书想法" onClose={() => setThought(undefined)}>
          <div className="h-[68dvh] min-h-0">
            <ThoughtThreadPanel
              bookKey={book.bookKey}
              version={draftVersion(book)}
              fileSha256={fileSha256}
              anchorCfi={thought.cfi}
              anchorQuote={thought.text}
              chapterTitle={location?.chapterTitle ?? ''}
              notes={notes}
              onClose={() => setThought(undefined)}
              onJumpToCfi={(cfi) => {
                setThought(undefined);
                void bridge.current?.goToCfi(cfi);
              }}
              onOpenReference={onOpenReference}
              {...thoughtActions}
            />
          </div>
        </ReferenceDialog>
      )}
      {selected && (
        <div role="group" aria-label="参考选文" className={selectionPanel + ' p-3 text-sm'}
          style={markPosition ? selectionPosition(markPosition) : { left: '50%', bottom: '2%', maxHeight: '46%' }}>
          <button type="button" className="float-right p-2" aria-label="关闭参考选文" onClick={closeMark}>
            <X size={18} />
          </button>
          <blockquote className="max-h-[28dvh] overflow-auto py-2">{selected.content}</blockquote>
          {selected?.isThought &&
            notes
              .filter((n) => n.isThought && n.cfi === selected.cfi && !n.isDeleted)
              .map((n) => {
                const source = parseReference(n.referenceJson);
                return (
                  <div key={n.noteKey} className="whitespace-pre-wrap p-2">
                    {n.readerNote}
                    {source && <ThoughtReference passage={source} onOpen={onOpenReference} />}
                  </div>
                );
              })}
          {!selected?.isThought && (
            <div className="flex flex-wrap items-center justify-center">
              <span className="mr-2">{markType === 'highlight' ? '高亮' : '划线'}</span>
              <MarkSwatches
                label={markType === 'highlight' ? '参考高亮' : '参考划线'}
                color={markColor}
                onPick={mark}
              />
            </div>
          )}
          <div className="mt-2 flex justify-between">
            <button
              type="button"
              className="p-2"
              onClick={() => {
                stagePassage(notePassage(book, selected));
                closeMark();
                setStaged(true);
              }}
            >
              暂存为出处
            </button>
            {selected && !selected.isThought && (
              <button type="button" className="p-2" onClick={() => void mark()}>
                移除标注{selected.readerNote?.trim() ? '，保留手记为想法' : ''}
              </button>
            )}
          </div>
        </div>
      )}
      {dialog === 'toc' && (
        <ReferenceDialog title="参考目录" guardReaderTouch onClose={() => setDialog(undefined)}>
          <ChapterList
            items={chapterRows}
            current={chapterRows.find((item) => item.href === location?.chapterHref)}
            render={(item, index) => (
              <button
                key={index}
                className={row}
                disabled={!item.href}
                style={{ paddingLeft: 12 + Math.min(item.level || 0, 5) * 14 }}
                aria-current={item.href === location?.chapterHref ? 'location' : undefined}
                onClick={() => {
                  setDialog(undefined);
                  void bridge.current?.goToHref(item.href).catch(() => setError('无法定位到参考章节。'));
                }}
              >
                {item.label}
              </button>
            )}
          />
          {!chapterRows.length && '暂无目录'}
        </ReferenceDialog>
      )}
      {dialog === 'search' && (
        <ReferenceDialog title="搜索参考书" onClose={() => setDialog(undefined)}>
          <form
            className="flex gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              void search();
            }}
          >
            <input
              autoFocus
              className="min-w-0 flex-1 rounded-xl border p-2"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="在参考书中查找原文"
            />
            <button type="submit" className="px-2" disabled={!query.trim() || searching}>
              查找
            </button>
          </form>
          <div className="overflow-auto">
            {searching && '正在查找…'}
            {!searching && results?.length === 0 && '没有找到匹配的原文。'}
            {results?.map((group, i) => (
              <div key={i}>
                <h4 className="mt-2 font-semibold">{group.label}</h4>
                {group.subitems?.map((hit, j) => (
                  <button
                    key={j}
                    className={row}
                    onClick={() => {
                      setDialog(undefined);
                      void bridge.current?.goToCfi(hit.cfi).catch(() => setError('无法定位到参考原文。'));
                    }}
                  >
                    {hit.excerpt?.pre}
                    <mark>{hit.excerpt?.match}</mark>
                    {hit.excerpt?.post}
                  </button>
                ))}
              </div>
            ))}
          </div>
        </ReferenceDialog>
      )}
    </section>
  );
}
