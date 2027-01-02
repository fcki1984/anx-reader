import type { DraftQuote } from '../api/chatDraftParts';
import { resolveTextHit, textChoice } from '../components/SearchPassages';
import { ReplyBadge } from '../components/BackgroundReply';
import { useReaderTurns } from '../reader/useReaderTurns';
import { nativeExternalLink } from '../nativeHost';
import { notify } from '../components/Notifications';
import { useBookExercises } from '../reader/BookScriptSetting';
import { ReadingAlert } from '../components/ReadingSyncStatus';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { SemanticBookSearch } from '../components/SemanticBookSearch';
import { BookmarkDeleteButton, BookNotesPanel, useBookNotesView } from '../reader/BookNotesPanel';
import { useReaderExit } from '../reader/readerReturn';
import { useReaderOverlay, useSpeechBar } from '../reader/useReaderOverlay';
import { FilteredChapters, HistoryButtons, SearchPreview } from '../reader/BookNavigation';
import { ChapterDiscussion, discussionIndex } from '../reader/ChapterDiscussion';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { EpubSelectionMenu } from '../reader/EpubSelectionMenu';
import { useThoughtActions } from '../reader/useThoughtActions';
import { useReadingMarks } from '../reader/useReadingMarks';
import { EpubEdge } from '../reader/readerChrome';
import { acceptsPageKey, useEpubNavigation } from '../reader/useEpubNavigation';
import '../reader/epubNavigation.css';
import { ReadingInfoBars } from '../reader/ReadingInfo';
import { toFoliateAnnotations, useEpubAnnotations } from '../reader/useEpubAnnotations';
import { notePassage, stagePassage, type NoteReference } from '../reader/noteReference';
import { usePendingThoughts } from '../reader/usePendingThoughts';
import { useReaderRules } from '../reader/useReaderRules';
import { BookOpening, rememberOpenedBook } from '../reader/bookFile';
import { frameStarted, OpeningStatus } from '../reader/OpeningStatus';
import { useResolvedProgress } from '../reader/useResolvedProgress';
import { useReadingClock } from '../reader/useReadingClock';
import { useOpeningTarget } from '../reader/readingVisit';
import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  BookMarked,
  Columns2,
  ChevronLeft,
  ChevronRight,
  Focus,
  Languages,
  List,
  MessageSquare,
  Search,
  SlidersHorizontal,
  Sparkles,
  Volume2,
  X,
} from 'lucide-react';
import { useLocation, useNavigate, useParams, useSearchParams } from 'react-router-dom';
import { useBookTranslation } from '../reader/useBookTranslation';
import { serviceName } from '../reader/translationPreferences';
import { useEpubStyle } from '../reader/useEpubStyle';
import { useReaderFont } from '../reader/useReaderFont';
import { StyleControls } from '../reader/EpubStylePanel';
import { ReadingRulesPanel } from '../reader/ReadingRulesPanel';
import { useReaderBack } from '../reader/useReaderBack';
import { useNativeReader } from '../reader/nativeReader';
import { useReaderBookMenu } from '../reader/ReaderBookMenu';
import { epubChapter } from '../reader/readerChapter';
import { captureReadingPage } from '../reader/pageCapture';
import { ReferencePane, useReferencePicker } from '../reader/ReferencePane';
import { availableEpub, sameEdition } from '../reader/referencePosition';
import { useEpubLocation } from '../reader/useEpubLocation';
import { outlineTree } from '../reader/epubOutline';
import { useBookOutline } from '../reader/useBookOutline';
import { ApiError, api, bookFileUrl, outbox } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { ComicReaderView } from '../reader/ComicReaderView';
import {
  FoliateBridge,
  type FoliateTranslationMode,
  type RelocatedPayload,
  type SearchResultPayload,
  type SelectionPayload,
  type TocItem,
} from '../reader/foliateBridge';
import { GlossaryModal } from '../reader/GlossaryModal';
import { useReaderChatLayout } from '../components/ChatDisplay';
import { InBookAiPanel } from '../reader/InBookAiPanel';
import { bookmarkFraction, bookmarkLabel, compareBookmarks } from '../reader/bookmarkProgress';
import { EpubProgressSlider } from '../reader/EpubProgressSlider';
import { onDemand } from '../components/onDemand';
import { buildReaderFrameUrl, paneColumnCount, toFoliateStylePayload } from '../reader/readerStyle';
import { AnnotationDrafts, draftVersion, type ThoughtAnchor } from '../reader/AnnotationDrafts';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { TtsControlBar } from '../reader/TtsControlBar';
import { useAnxTheme } from '../theme/ThemeContext';

type SidePanel = 'none' | 'toc' | 'notes' | 'search' | 'style' | 'thought' | 'ai' | 'rules';

const PdfReaderView = onDemand(() => import('../reader/PdfReaderView').then((m) => m.PdfReaderView), 'PDF 阅读器');

type RetryTarget = { version?: string | null; cfi?: string; recovery?: 'start' | 'saved' };

export function ReaderPage() {
  const { bookKey: rawKey } = useParams();
  const [searchParams] = useSearchParams();
  const bookKey = rawKey ? decodeURIComponent(rawKey) : '';
  const { key } = useLocation();
  const target = searchParams.get('cfi');
  const initialCfiParam = useOpeningTarget(target);
  const exit = useReaderExit();

  // Remount the opening attempt on retry, including fresh metadata. Keep
  // a deliberate in-session anchor only while retrying the same edition.
  const [retry, setRetry] = useState<RetryTarget & { attempt: number; key: string }>();
  const again = (target?: RetryTarget) =>
    setRetry((old) => ({ ...target, attempt: (old?.attempt ?? 0) + 1, key: bookKey }));
  return <ReaderAttempt key={JSON.stringify([bookKey, target && key, retry?.attempt])} bookKey={bookKey}
    initialCfiParam={initialCfiParam} expectedVersion={searchParams.get('sha')} exit={exit}
    again={again} retry={retry?.key === bookKey ? retry : undefined} />;
}

function ReaderAttempt({ bookKey, initialCfiParam, expectedVersion, exit, again, retry }: {
  bookKey: string;
  initialCfiParam: string | null;
  expectedVersion: string | null;
  exit: ReturnType<typeof useReaderExit>;
  again: (target?: RetryTarget) => void;
  retry?: RetryTarget;
}) {
  const bookQuery = useQuery({
    queryKey: ['book', bookKey],
    queryFn: () => api.getBook(bookKey),
    enabled: Boolean(bookKey),
    // A cached book may predate a different device's last page turn.
    refetchOnMount: 'always',
  });

  const opening = useMemo(() => new BookOpening(bookKey, expectedVersion), [bookKey, expectedVersion]);
  React.useLayoutEffect(opening.mount, [opening]);
  const confirmed = useRef(false);
  const error = bookQuery.error;
  // A transient gateway page cannot revoke an already confirmed reader.
  // A cold open still waits for a successful, current metadata response.
  const denied = error instanceof ApiError && (
    (error.status === 401 && error.code === 'unauthorized') ||
    (error.status === 403 && ['denied', 'forbidden'].includes(error.code)) ||
    (error.status === 404 && error.code === 'book_not_found') ||
    (error.status === 409 && ['library_changed', 'device_changed', 'source_changed', 'book_changed'].includes(error.code))
  );
  const loading = !confirmed.current && bookQuery.isFetching;
  const book = !denied && (confirmed.current || (bookQuery.isFetchedAfterMount && bookQuery.isSuccess))
    && bookQuery.data?.bookKey === bookKey ? bookQuery.data : undefined;
  const readable = !loading && !!book?.hasFile && !book.isDeleted &&
    (!expectedVersion || expectedVersion === book.fileSha256);
  React.useLayoutEffect(() => {
    if (loading) return;
    if (book) confirmed.current = true;
    if (readable && book) opening.prepare(book);
    else opening.drop();
  }, [opening, loading, readable, book?.fileSha256, book?.filePath, book?.format, book?.fileSizeBytes]);
  React.useLayoutEffect(() => {
    if (readable && book) return outbox.trackReading(bookKey, book);
    // Keep the original cursor over background refreshes of the same edition.
  }, [bookKey, readable, book?.fileSha256]);
  if (loading || !book) {
    const failure = denied ? '未找到书籍或已失去访问权限，请核对当前书库。' :
      '未能获取最新书籍信息，请检查连接后重试。';
    return <div className="anx-surface relative h-full">
      <OpeningStatus stage="正在加载书籍信息…" error={loading ? null : failure}
        retry={() => again(retry)} exit={exit} />
    </div>;
  }

  if ((expectedVersion && expectedVersion !== book.fileSha256) || !book.hasFile || book.isDeleted) {
    const failure = book.isDeleted
      ? '这本书已移至回收站。'
      : !book.hasFile
        ? '云库中缺少这本书的原件。'
        : exit.chat ? '原件版本已变化，请返回对话核对关联书籍。' : '原件版本已变化，无法按原引文定位。';
    return <div className="anx-surface relative h-full">
      <OpeningStatus stage="" error={failure} retry={() => again(retry)} exit={exit} />
    </div>;
  }
  const fmt = book.format.toLowerCase();
  if (fmt === 'pdf') {
    return (
      <PdfReaderView
        key={JSON.stringify([bookKey, draftVersion(book)])}
        loadExit={exit}
        book={book}
        initialCfiParam={initialCfiParam}
      />
    );
  }
  if (fmt === 'cbz') {
    return (
      <ComicReaderView
        key={bookKey}
        book={book}
        initialCfiParam={initialCfiParam}
      />
    );
  }
  const target = retry?.version === book.fileSha256 ? retry : undefined;
  return (
    <EpubReaderView
      key={JSON.stringify([bookKey, book.filePath, book.fileSha256])}
      book={book}
      opening={opening}
      retry={again}
      initialCfiParam={target?.recovery ? null : target?.cfi || initialCfiParam}
      recovery={target?.recovery}
    />
  );
}

function EpubReaderView({
  book,
  opening,
  retry,
  recovery,
  initialCfiParam,
}: {
  book: CloudBook;
  opening: BookOpening;
  retry: (target: RetryTarget) => void;
  recovery?: RetryTarget['recovery'];
  initialCfiParam: string | null;
}) {
  const bookKey = book.bookKey;
  const fileSha256 = book.fileSha256 || undefined;
  const navigate = useNavigate();
  const exit = useReaderExit();
  const queryClient = useQueryClient();
  const { tokens, prefs, reduceMotion } = useAnxTheme();

  const iframeRef = useRef<HTMLIFrameElement>(null);
  const bridgeRef = useRef<FoliateBridge | null>(null);
  const frameTokenRef = useRef(
    typeof crypto !== 'undefined' && crypto.randomUUID
      ? crypto.randomUUID()
      : `${Date.now()}-${Math.random()}`,
  );

  const style = useEpubStyle();
  const styleCfg = style.cfg;
  const readerFont = useReaderFont(
    styleCfg.fontName,
    styleCfg.fontPath,
    style.fontOptions,
    style.fontLoading,
    style.reloadFonts,
  );
  const [reference, setReference] = useState<CloudBook>();
  const paired = !!reference;
  const readerStyleCfgRef = useRef(styleCfg);
  const readerStyleCfg = useMemo(() => {
    const next = {
      ...styleCfg,
      maxColumnCount: paneColumnCount(styleCfg.maxColumnCount, paired),
      fontName: readerFont.name,
      fontPath: readerFont.path,
    };
    const current = readerStyleCfgRef.current;
    if (
      Object.keys(next).length === Object.keys(current).length &&
      Object.keys(next).every((key) => Object.is(next[key as keyof typeof next], current[key as keyof typeof current]))
    ) return current;
    readerStyleCfgRef.current = next;
    return next;
  }, [styleCfg, readerFont.name, readerFont.path, paired]);
  const [ruleSelection, setRuleSelection] = useState('');
  const [rulesTab, setRulesTab] = useState<'chapters' | 'replacements'>('replacements');
  const [ruleTarget, setRuleTarget] = useState<string>();
  const [ruleParams, setRuleParams] = useSearchParams();
  const [reload, setReload] = useState(0);
  const [stage, setStage] = useState('正在加载阅读器…');
  // A reply to a previous frame's replacement request must not satisfy a
  // request with the same sequence number in its newly loaded chapter.
  const frameToken = frameTokenRef.current + ':' + reload;
  const [savingBookmark, setSavingBookmark] = useState(false);
  const [notice, setNotice] = useState('');
  const [externalLink, setExternalLink] = useState('');
  const [zoom, setZoom] = useState(1);
  const [outline, setOutline] = useBookOutline(book);
  const alternateToc = useMemo(() => outline && outlineTree(outline.rows), [outline]);
  const [translationError, setTranslationError] = useState('');
  const [source, setSource] = useState<{ passage: NoteReference; revision: number }>();
  const [requestedPanel, setSidePanel] = useState<SidePanel>('none');
  const chatPanel = useReaderChatLayout(requestedPanel === 'ai', paired);
  const overlay = useReaderOverlay(requestedPanel, 840, chatPanel.layout === 'popup', closePanel);
  const { panel: sidePanel, blocked } = overlay;
  const noteView = useBookNotesView();
  const [toc, setToc] = useState<TocItem[]>([]);
  const [pageReady, setPageReady] = useState(false);
  const exercises = useBookExercises();
  useEffect(() => {
    if (!pageReady || !exercises || book.format.toLowerCase() !== 'epub') return;
    void bridgeRef.current?.call('__anxEnableExercises')
      .catch(() => setNotice('未能加载本书互动内容，仍可阅读原文。'));
  }, [pageReady, exercises, book.format]);
  const [location, relocate] = useEpubLocation(bridgeRef, pageReady, outline, setNotice);
  // A reviewed proposal opens a saved rule. No activation or jump is implied.
  useEffect(() => {
    const kind = ruleParams.get('rules'), id = ruleParams.get('rule');
    if (!pageReady || (kind !== 'chapters' && kind !== 'replacements') ||
        !id || !/^[a-zA-Z0-9_-]{1,128}$/.test(id) || ruleParams.get('sha') !== book.fileSha256) return;
    setRuleSelection('');
    setRuleTarget(id);
    setRulesTab(kind);
    setSidePanel('rules');
    const next = new URLSearchParams(ruleParams);
    next.delete('rules');
    next.delete('rule');
    setRuleParams(next, { replace: true });
  }, [pageReady, ruleParams, setRuleParams, book.fileSha256]);
  const [frameError, setFrameError] = useState<{ message: string; code?: string } | null>(null);
  const returnToSaved = !!initialCfiParam && !!book.lastReadPosition && !reload;
  const [selection, setSelection] = useState<SelectionPayload | null>(null);
  const marks = useReadingMarks();
  const selectionBack = useRef<() => boolean>(null);
  const closeSelection = () => {
    setSelection(null);
    void bridgeRef.current?.clearSelection();
  };
  const [thoughtAnchor, setThoughtAnchor] = useState<(ThoughtAnchor & { fromNotes?: boolean }) | null>(null);
  function closePanel() {
    setSidePanel(requestedPanel === 'thought' && thoughtAnchor?.fromNotes ? 'notes' : 'none');
  }
  const [shareQuote, setShareQuote] = useState<string | null>(null);
  const [zoomImage, setZoomImage] = useState<string | null>(null);
  const [readingFocus, setReadingFocus] = useState(false);

  // Search state
  const [history, setHistory] = useState({ back: false, forward: false });
  const [searchPreview, setSearchPreview] = useState<{
    label?: string; hit: NonNullable<SearchResultPayload['subitems']>[number];
  }>();
  const [searchQuery, setSearchQuery] = useState('');
  const searchTerm = useRef('');
  const searchSequence = useRef(0);
  const [searchFailed, setSearchFailed] = useState(false);
  const [searchResults, setSearchResults] = useState<SearchResultPayload[]>([]);
  const [searchProgress, setSearchProgress] = useState<number>(1);

  // M4 Bilingual translation, TTS, Glossary & In-Book AI state
  const [showTranslateMenu, setShowTranslateMenu] = useState(false);
  const [showGlossary, setShowGlossary] = useState(false);
  const bilingual = useBookTranslation(book, bridgeRef, pageReady, showTranslateMenu, setTranslationError);
  const { mode: translationMode, stacked, cachedOnly, resume } = bilingual.session;
  const { current: translationRef, setStacked, reset: resetTranslation } = bilingual;
  const [showTtsBar, setShowTtsBar] = useState(false);
  const renderSpeechBar = useSpeechBar(showTtsBar, 840);
  const [searchQuotes, setSearchQuotes] = useState<DraftQuote[]>();
  const [aiQuote, setAiQuote] = useState<{ text: string; cfi: string; chapter?: string; href?: string; currentCfi?: string } | null>(null);
  const ttsBack = useRef<() => void>(null);
  const narrating = useRef(false);
  const referenceBack = useRef<() => void>(null);
  const activeSelection = useRef<(() => void) | null>(null);
  const [footnote, setFootnote] = useState(false);
  const notesQuery = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
    enabled: Boolean(bookKey),
  });

  const locateBookmark = useCallback(async () => {
    const bridge = bridgeRef.current;
    if (!bridge || !pageReady || !location?.cfi) throw Error();
    const data = notesQuery.data ?? (await notesQuery.refetch({ throwOnError: true })).data;
    if (!data) throw Error();
    const bookmarks = data.notes.filter((n) => n.type === 'bookmark' && !n.isDeleted);
    if (!bookmarks.length) return;
    const cfi = await bridge.call<string>('__anxBookmark', bookmarks.map((n) => n.cfi));
    if (typeof cfi !== 'string') throw Error();
    return bookmarks.find((n) => n.cfi === cfi);
  }, [pageReady, location?.cfi, notesQuery.data, notesQuery.refetch]);
  const currentChapter = pageReady && bridgeRef.current
    ? (limit?: number) => epubChapter(bridgeRef.current!, location?.chapterHref, alternateToc ?? toc, limit, location?.cfi)
    : undefined;
  const bookMenu = useReaderBookMenu(
    location ? { ...book, lastReadPosition: location.cfi, readingPercentage: location.percentage } : book,
    () => setSidePanel('notes'),
    {
      locate: locateBookmark,
      busy: savingBookmark,
      change: async (existing) => {
        const bridge = bridgeRef.current;
        if (!bridge || savingBookmark) return;
        try {
          if (!existing) {
            // Foliate supplies the actual range, excerpt and fraction to onBookmark.
            await bridge.addBookmarkHere();
            return;
          }
          // A frame relocation may be in flight when the user confirms removal.
          if ((await bridge.call('__anxBookmark', [existing.cfi])) !== existing.cfi) {
            setNotice('当前页已变化，请重新查看书签。');
            return;
          }
          if (bridgeRef.current === bridge) void removeBookmark(existing);
        } catch {
          setNotice('暂时无法读取书签位置，请翻页后重试。');
        }
      },
    },
  );

  async function saveBookmark(remove: boolean, write: () => Promise<void>) {
    const failure = '未能确认书签变更，请核对云端书签后重试。';
    setSavingBookmark(true);
    try {
      await write();
      setNotice((message) => message === failure ? '' : message);
      bookMenu.showReceipt(remove ? '已移除书签' : '已添加书签');
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    } catch {
      setNotice(failure);
    } finally {
      setSavingBookmark(false);
    }
  }
  function removeBookmark(note: CloudNote) {
    return saveBookmark(true, () => api.deleteNote(note.noteKey, note.serverSeq, notesRef.current));
  }
  const picker = useReferencePicker(book, paired, selected => {
    setSidePanel('none');
    setShowTranslateMenu(false);
    setSource(undefined);
    setReference(selected);
  });
  const choosingReference = picker.choosing;
  const nav = useEpubNavigation({
    bridge: bridgeRef,
    swap: styleCfg.swapPageTurnArea,
    locked: !!(!pageReady || showTranslateMenu || bookMenu.dismiss || requestedPanel !== 'none' || choosingReference || showGlossary),
    blocked: !pageReady || blocked.current || footnote,
    activeSelection,
    dismissSelection: selection ? closeSelection : undefined,
    dismiss: showTranslateMenu ? () => setShowTranslateMenu(false) : undefined,
  });
  const { visible: chromeVisible, keyDown, prev, next } = nav;
  const closeLayer = useReaderBack(
    bookMenu.dismiss,
    choosingReference && picker.close,
    zoomImage && (() => setZoomImage(null)),
    externalLink && (() => setExternalLink('')),
    shareQuote && (() => setShareQuote(null)),
    showGlossary && (() => setShowGlossary(false)),
    showTranslateMenu && (() => setShowTranslateMenu(false)),
    showTtsBar && (() => ttsBack.current?.()),
    requestedPanel !== 'none' && closePanel,
    selection && (() => {
      if (!selectionBack.current?.()) closeSelection();
    }),
    footnote && (() => {
      setFootnote(false);
      void bridgeRef.current?.call('closeFootNote');
    }),
    readingFocus && (() => {
      setReadingFocus(false);
      void bridgeRef.current?.setReadingFocus(false);
    }),
    reference && (() => referenceBack.current ? referenceBack.current() : setReference(undefined)),
  );

  const replacements = useReaderRules(bookKey);
  const { rules } = replacements;
  const editDisplay = useRef(replacements.edit);
  editDisplay.current = replacements.edit;
  // Retain failed display inputs for a local retry, even if the translation
  // service has no cache. Never carry them into another chapter or session.
  const retryLines = useRef(new Map<string, string[]>());
  React.useLayoutEffect(() => {
    retryLines.current = new Map();
  }, [bookKey, fileSha256, location?.chapterHref, translationMode, cachedOnly, bilingual.session.scope]);
  const translationJobs = useRef<AbortController | null>(null);
  const translate = useCallback(
    async (texts: string[]) => {
      const active = translationRef.current;
      const signal = translationJobs.current?.signal;
      if (active.mode === 'off' || !active.scope) return texts.map(() => '');
      const saved = retryLines.current;
      const key = JSON.stringify(texts);
      const lines = saved.get(key) ?? [];
      let missing = 0;
      saved.delete(key);
      for (let i = lines.length; i < texts.length; i += 32) {
        if (translationRef.current !== active)
          return texts.map(() => '');
        const result = await api
          .translateTexts({
            texts: texts.slice(i, i + 32),
            bookKey,
            cachedOnly: active.cachedOnly,
            scope: active.scope,
            provider: active.provider,
            sourceLang: active.sourceLang,
            targetLang: active.targetLang,
          }, signal)
          .catch((e) => {
            if (signal?.aborted || translationRef.current !== active) return;
            if (e.status === 409) resetTranslation();
            setTranslationError(e.message);
          });
        // Preserve completed batches. Missing lines can be retried explicitly
        // without submitting any of the successful sentences again.
        if (!result) {
          while (lines.length < texts.length) lines.push('');
          break;
        }
        lines.push(...result.translations);
        missing += result.failedIndices?.length ?? 0;
      }
      if (signal?.aborted || translationRef.current !== active) return texts.map(() => '');
      if (missing) setTranslationError(`有 ${missing} 段未译，已保留其余译文。`);
      const edits = await editDisplay.current(lines, true, () => {
        if (lines.every(Boolean)) saved.set(key, lines.slice());
      });
      for (const [i, text] of edits)
        if (lines[i]) lines[i] = text || '\u200b';
      return lines;
    },
    [bookKey, translationRef, resetTranslation],
  );

  const notes = usePendingThoughts(notesQuery.data?.notes ?? [], bookKey);
  const thoughtActions = useThoughtActions(bookKey, notes, fileSha256);
  const notePreferences = useSharedPreferences('notes');
  const latestLocationRef = useRef<RelocatedPayload | null>(null);
  // Keep the original reading anchor (including the other device's percentage)
  // separate from the range that fits this screen after each layout.
  const readingPosition = useRef<RelocatedPayload | null>(
    recovery !== 'start' && book.lastReadPosition
      ? { cfi: book.lastReadPosition, percentage: book.readingPercentage } : null,
  );
  const lastSavedPosition = useRef(readingPosition.current);
  const restoring = useRef(false);
  const progressTimerRef = useRef<number | null>(null);

  const flushProgress = useCallback(
    () => {
      const loc = readingPosition.current;
      const saved = lastSavedPosition.current;
      if (restoring.current || !bookKey || !loc?.cfi ||
          (loc.cfi === saved?.cfi && (loc.percentage === 1) === (saved.percentage === 1))) return;
      lastSavedPosition.current = loc;
      void api
        .updateProgress(bookKey, {
          fileSha256,
          lastReadPosition: loc.cfi,
          readingPercentage: Number.isFinite(loc.percentage) ? loc.percentage : 0,
          chapterTitle: loc.chapterTitle,
        })
        .catch(() => {
          if (lastSavedPosition.current === loc) lastSavedPosition.current = null;
        });
    },
    [bookKey, fileSha256],
  );

  const readyToRead = pageReady && !frameError && !!location?.cfi;
  const recordActivity = useReadingClock(bookKey, readyToRead, flushProgress, narrating, fileSha256);
  const rememberPosition = useCallback((loc: RelocatedPayload) => {
    if (restoring.current || !loc.cfi) return;
    recordActivity();
    readingPosition.current = loc;
    outbox.markPosition(bookKey, { fileSha256, lastReadPosition: loc.cfi, readingPercentage: loc.percentage });
    if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    progressTimerRef.current = window.setTimeout(flushProgress, 1500);
  }, [flushProgress, recordActivity, bookKey]);

  const restorePosition = async (position: RelocatedPayload) => {
    if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    restoring.current = true;
    try {
      const target = await bridgeRef.current?.goToCfi(position.cfi, true);
      if (!target) throw Error();
      readingPosition.current = position;
      lastSavedPosition.current = position;
    } catch {
      setNotice('无法定位其他设备的进度。');
      return;
    } finally {
      restoring.current = false;
    }
  };
  useResolvedProgress(bookKey, (cfi, percentage) => {
    void restorePosition({ cfi, percentage });
  }, pageReady);
  useEffect(
    () => () => {
      if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    },
    [],
  );

  const notesRef = useEpubAnnotations(bridgeRef, pageReady, notes);

  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    void bridgeRef.current
      .readingFeatures(
        { convertChineseMode: styleCfg.convertChineseMode, bionicReadingMode: styleCfg.bionicReading },
        (readingPosition.current ?? latestLocationRef.current)?.cfi,
      )
      .catch(() => {});
  }, [styleCfg.convertChineseMode, styleCfg.bionicReading, pageReady]);

  const fontUrl = readerFont.url;
  const openingFont = useRef({ fontName: readerFont.name, fontPath: fontUrl });
  openingFont.current = { fontName: readerFont.name, fontPath: fontUrl };

  const [mountedRules, setMountedRules] = useState<string>();
  React.useLayoutEffect(() => {
    if (!replacements.ready || replacements.signature === mountedRules) return;
    setMountedRules(replacements.signature);
    if (mountedRules === undefined) return;
    setPageReady(false);
    setFrameError(null);
    setStage('正在重新排版正文…');
    setSelection(null);
    setReadingFocus(false);
    setShowTtsBar(false);
    setReload((v) => v + 1);
  }, [replacements.ready, replacements.signature, mountedRules]);

  // Compute initial reader-frame URL ONCE when book first loads (subsequent style changes use changeStyle)
  const initialFrameUrl = useMemo(() => {
    if (!book || !book.hasFile || mountedRules === undefined) return null;
    const initialStyle = toFoliateStylePayload(readerStyleCfg, {
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion,
      isDark: tokens.isDark,
      eInk: prefs.eInk,
    });
    return buildReaderFrameUrl({
      bookUrl: bookFileUrl(book),
      hostFile: true,
      replaceText: replacements.replaceText,
      bionicReading: styleCfg.bionicReading,
      initialCfi:
        (reload && (readingPosition.current ?? latestLocationRef.current)?.cfi) ||
        (recovery === 'start' ? '' : initialCfiParam?.startsWith('epubcfi(') ? initialCfiParam : book.lastReadPosition || ''),
      frameToken,
      // CSS is sent after the frame is ready. Keep user text out of URL logs.
      stylePayload: { ...initialStyle, customCSS: '' },
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [book?.bookKey, book?.fileSha256, initialCfiParam, recovery, reload, mountedRules]);

  React.useLayoutEffect(() => {
    const jobs = new AbortController();
    translationJobs.current = jobs;
    return () => jobs.abort();
  }, [bookKey, initialFrameUrl, translationMode, cachedOnly, bilingual.session.scope]);

  const seekId = useRef(0);
  const seekSequence = useRef(0);
  // Attach before a warm iframe can ask for its validated file.
  React.useLayoutEffect(() => {
    if (!initialFrameUrl) return;
    setFootnote(false);
    seekId.current = 0;
    let loaded = false;
    const bridge = new FoliateBridge(() => iframeRef.current?.contentWindow ?? null, frameToken, {
      ...nav.events,
      onOpenBookFile: async () => {
        const opened = await opening.take(book, () => openingFont.current);
        const result = opened.file
          ? { ...opened, initialProgress: readingPosition.current?.percentage ?? 0 } : opened;
        const passage = exit.passage;
        // Verify a quoted range before accepting it. Keep the text out of
        // request URLs and leave point bookmarks on their locator-only path.
        if (result.file && !reload && passage?.bookKey === bookKey &&
            passage.cfi === initialCfiParam && passage.cfi.includes(',') && passage.content)
          return { ...result, expectedText: passage.content };
        return result.file && (reload || !initialCfiParam) ? { ...result, pageAnchor: true } : result;
      },
      onOpeningStage: setStage,
      onLoadEnd: ({ initialTarget }) => {
        loaded = true;
        rememberOpenedBook(book);
        setPageReady(true);
        if (!reload && initialCfiParam?.startsWith('epubcfi(') && initialTarget?.resolved && latestLocationRef.current)
          rememberPosition({ ...latestLocationRef.current, cfi: initialCfiParam });
        if (
          !reload &&
          initialCfiParam &&
          !initialCfiParam.startsWith('epubcfi(') &&
          !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(initialCfiParam)
        )
          void bridge.goToHref(initialCfiParam).catch(() => setFrameError({ message: '未能打开引文章节' }));
        setFrameError(null);
      },
      onBookHistory: setHistory,
      onSetToc: (items) => setToc(items),
      onReadingPosition: (loc) => {
        if (loaded && (loc.seekId ?? 0) >= seekId.current) rememberPosition(loc);
      },
      onRelocated: (loc) => {
        if ((loc.seekId ?? 0) < seekId.current) return;
        latestLocationRef.current = loc;
        outbox.markPosition(bookKey, { fileSha256, lastReadPosition: loc.cfi, readingPercentage: loc.percentage }, { first: true });
        relocate(loc);
      },
      onRenderAnnotations: () => {
        void bridge.renderAnnotations(toFoliateAnnotations(notesRef.current)).catch(() => {});
      },
      onAnnotationClick: (ann) => {
        const matched = notesRef.current.find(
          (n) =>
            !n.isDeleted &&
            (ann.id ? n.noteKey === ann.id : n.cfi === (ann.value ?? ann.cfi) && (ann.value || n.isThought)),
        );
        if (matched) {
          setThoughtAnchor({
            cfi: matched.cfi,
            quote: matched.content,
            chapter: matched.chapter,
          });
          setSidePanel('thought');
        }
      },
      onSelectionEnd: (sel) => {
        if (sel.text?.trim()) {
          setShowTranslateMenu(false);
          setSelection(sel);
        }
      },
      onSelectionCleared: () => setSelection(null),
      onImageClick: (base64) => {
        setZoom(1);
        setZoomImage(base64);
      },
      onFootnote: setFootnote,
      onReadingFocusClosed: () => setReadingFocus(false),
      onExternalLink: (url) => {
        if (/^https?:\/\//i.test(url)) setExternalLink(url);
      },
      onSearch: (res) => {
        if (!searchTerm.current || res.requestId !== searchSequence.current) return;
        if (res.failed) setSearchFailed(true);
        if (typeof res.process === 'number') {
          setSearchProgress(res.process);
        } else if (res.subitems?.length) {
          setSearchResults((prev) => [...prev, res]);
        }
      },
      onBookmark: ({ remove, detail }) => {
        if (!bookKey) return;
        if (remove) {
          const existing = notesRef.current.find((n) => n.type === 'bookmark' && !n.isDeleted && n.cfi === detail.cfi);
          if (existing) void removeBookmark(existing);
          return;
        }
        const fraction = bookmarkFraction(detail.percentage);
        if (fraction === undefined || !detail.cfi) {
          setNotice('暂时无法读取书签位置，请翻页后重试。');
          return;
        }
        void saveBookmark(false, () => api.createNote(bookKey, {
          fileSha256,
          type: 'bookmark',
          cfi: detail.cfi,
          content: detail.content || '书签',
          chapter: latestLocationRef.current?.chapterTitle ?? '',
          color: String(fraction),
        }));
      },
      onKeyDown: ({ key }) => {
        if (key !== 'Escape') keyDown(key);
        else if (window.history.state?.anxReaderLayer) closeLayer();
        else nav.hide();
      },
      onFrameError: (failure) => {
        loaded = false;
        opening.drop();
        setFrameError(failure);
      },
      onTranslateParallel: async (texts) => {
        if (!texts.length) return [];
        try {
          return await translate(texts);
        } catch (e) {
          setTranslationError((e as Error).message);
          return texts.map(() => null);
        }
      },
      onTranslateText: async (text, sentences) => {
        try {
          if (sentences?.length) return await translate(sentences);
          return (await translate([text]))[0];
        } catch (e) {
          setTranslationError((e as Error).message);
          return null;
        }
      },
      onParallelMenu: () => {
        nav.show();
        setShowTranslateMenu((v) => !v);
      },
      onParallelReturnTap: () => {
        setStacked(false);
      },
      onReplaceChapterText: replacements.edit,
    });
    bridgeRef.current = bridge;
    return () => {
      bridge.dispose();
      bridgeRef.current = null;
    };
  }, [
    initialFrameUrl,
    opening,
    mountedRules,
    frameToken,
    relocate,
    closeLayer,
    bookKey,
    rememberPosition,
    queryClient,
    rules,
    translate,
    setStacked,
  ]);

  // Queue the column change as the panes resize. Keep the existing frame and its anchor.
  React.useLayoutEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    const payload = toFoliateStylePayload(readerStyleCfg, {
      fontUrl,
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion,
      isDark: tokens.isDark,
      eInk: prefs.eInk,
    });
    void bridgeRef.current.changeStyle(payload).catch(() => {});
  }, [readerStyleCfg, fontUrl, tokens.paper, tokens.ink, reduceMotion, tokens.isDark, prefs.eInk, pageReady]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (!acceptsPageKey(e) || document.querySelector('dialog[open]')) return;
      if (e.target instanceof Element && e.target !== document.body &&
          !e.target.closest('[data-epub-main]')) return;
      if (keyDown(e.key)) e.preventDefault();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [keyDown]);

  const handleHighlightSelection = async (selection: SelectionPayload, hexColor: string, automatic = false) => {
    if (automatic && !notesQuery.isSuccess) throw Error('尚未核对已有笔记');
    if (automatic && notes.some((n) => !n.isDeleted && n.type !== 'bookmark' && n.cfi === selection.cfi)) return;
    await api.createNote(
      bookKey,
      {
        fileSha256,
        type: marks.markType,
        cfi: selection.cfi,
        content: selection.text,
        chapter: location?.chapterTitle ?? '',
        color: hexColor,
      },
      notes,
    );
    marks.rememberColor(hexColor);
    if (!automatic) closeSelection();
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  const openNoteReference = (target: CloudBook, passage: NoteReference) => {
    setSource(old => ({ passage, revision: (old?.revision ?? 0) + 1 }));
    setReference(target);
    setSidePanel('none');
  };

  const handleOpenThoughtForSelection = (selection: SelectionPayload) => {
    setThoughtAnchor({
      cfi: selection.cfi,
      quote: selection.text,
      chapter: location?.chapterTitle ?? '',
    });
    setSelection(null);
    void bridgeRef.current?.clearSelection();
    setSidePanel('thought');
  };

  const handleRunSearch = async () => {
    const bridge = bridgeRef.current;
    const term = searchQuery.trim();
    if (!term || !bridge) return;
    const requestId = ++searchSequence.current;
    searchTerm.current = term;
    setSearchResults([]);
    setSearchFailed(false);
    setSearchProgress(0);
    try {
      // Foliate starts a fresh search and cancels its predecessor.
      await bridge.search(term, requestId);
    } catch {
      if (searchSequence.current !== requestId || searchTerm.current !== term || bridgeRef.current !== bridge) return;
      setSearchProgress(1);
      setSearchFailed(true);
    }
  };

  const activePaper = prefs.eInk ? tokens.paper : styleCfg.customPaperColor || tokens.paper;
  const activeInk = prefs.eInk ? tokens.ink : styleCfg.customInkColor || tokens.ink;
  async function seek(fraction: number) {
    const bridge = bridgeRef.current;
    if (!bridge || !pageReady) return;
    const id = ++seekSequence.current;
    seekId.current = id;
    try {
      if (await bridge.goToPercent(fraction, id)) return;
    } catch { /* A disposed or superseded frame does not own this seek. */ }
    if (bridgeRef.current === bridge && seekId.current === id) {
      setNotice('未能跳转到所选位置，请重试。');
      seekId.current = latestLocationRef.current?.seekId ?? 0;
    }
  }
  const conflictCount = notes.filter((n) => !n.isDeleted && n.hasConflict).length;
  const leave = () => {
    flushProgress();
    exit.leave();
  };
  const traverse = (direction: 'back' | 'forward') => void bridgeRef.current?.call(direction);
  const { alert: replyAlert, focus: replyFocus, initialSession, readingVisit } = useReaderTurns(bookKey, sidePanel, notes,
    () => { setAiQuote(null); setSidePanel('ai'); },
    note => {
      setThoughtAnchor({ cfi: note.cfi, quote: note.content, chapter: note.chapter });
      setSidePanel('thought');
    }, readyToRead ? exit.chat : undefined, fileSha256);
  const compare = picker.compare;
  const togglePanel = (panel: SidePanel) => setSidePanel((p) => p === panel ? 'none' : panel);
  const tools = {
    ...(availableEpub(book) && { compare }),
    translate: () => setShowTranslateMenu((v) => !v),
    focus: () => {
      const enable = !readingFocus;
      void bridgeRef.current?.setReadingFocus(enable).then((active) => {
        setReadingFocus(active);
        if (enable && !active) setNotice('此页没有可聚焦的段落。');
      }).catch(() => setNotice('无法开启阅读聚焦。'));
    },
    search: () => togglePanel('search'),
    ai: () => {
      setAiQuote(null);
      togglePanel('ai');
    },
    notes: () => togglePanel('notes'),
    tts: () => setShowTtsBar((v) => !v),
    style: () => togglePanel('style'),
    toc: () => togglePanel('toc'),
    more: bookMenu.open,
  };
  const { native, onDrafts } = useNativeReader({
    format: 'epub', title: book.title, subtitle: location?.chapterTitle || book.author || '',
    // The host draws its own controls independently of browser hover.
    visible: true, busy: savingBookmark,
    progress: location?.percentage ?? book.readingPercentage ?? 0,
    page: location?.chapterCurrentPage ?? 0, pages: location?.chapterTotalPages ?? 0,
    canBack: history.back, canForward: history.forward,
    active: [readingFocus && 'focus', translationMode !== 'off' && 'translate'].filter((id) => id !== false),
    webLayer: !readyToRead || paired || choosingReference || sidePanel !== 'none' ||
      !!(bookMenu.layer || selection || footnote || zoomImage || shareQuote || externalLink ||
         searchPreview || showTranslateMenu || showGlossary || renderSpeechBar ||
         notice || translationError || conflictCount),
    activity: recordActivity, leave, history: traverse, prev, next, seek, tools,
  });

  return (
    <div
      className={`relative flex h-full w-screen overflow-hidden ${reference ? 'flex-col min-[640px]:landscape:flex-row min-[900px]:flex-row' : chatPanel.vertical ? 'flex-col' : ''}`}
      data-epub-reader
      data-reader-paper={activePaper}
      style={{ backgroundColor: activePaper, color: activeInk }}
    >
      {bookMenu.layer}
      {/* Main Reading Viewport */}
      <div
        {...nav.rootProps}
        data-epub-main
        inert={overlay.active}
        className="relative flex min-h-0 min-w-0 flex-1 flex-col"
        style={{ containerType: 'inline-size' }}
      >
        {/* Chrome floats over the same paginated viewport in both states. */}
        <div className="absolute inset-x-0 top-0 z-20">
          {!native && nav.reveal}
          {chromeVisible && !native && (
            <header
              {...nav.toolbarProps}
              className="anx-reader-header z-20 flex min-h-14 shrink-0 items-center justify-between border-b px-3 backdrop-blur-md"
              style={{
                backgroundColor: 'var(--anx-surface-container)',
                borderColor: 'var(--anx-outline-variant)',
                color: 'var(--anx-on-surface)',
              }}
            >
              <div className="flex min-w-0 grow items-center gap-2">
                <button
                  type="button"
                  onClick={leave}
                  className="flex size-10 shrink-0 items-center justify-center rounded-full hover:opacity-75"
                  aria-label={exit.label}
                >
                  <ArrowLeft size={20} />
                </button>
                <div className="min-w-0 grow">
                  <div className="truncate font-semibold text-[15px]">{book?.title ?? '正在打开…'}</div>
                  <div className="truncate text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                    {location?.chapterTitle || book?.author || ''}
                  </div>
                </div>
                {pageReady && (
                  <HistoryButtons {...history} go={traverse} />
                )}
                <ReadingAlert />
              </div>

              <div className="anx-reader-actions relative flex shrink-0 items-center gap-1">
                {availableEpub(book) && (
                  <button
                    type="button"
                    title="并排阅读"
                    disabled={!pageReady}
                    className="grid size-10 shrink-0 place-items-center rounded-full hover:opacity-75"
                    onClick={compare}
                  >
                    <Columns2 size={19} />
                  </button>
                )}
                <button
                  type="button"
                  data-testid="epub-translate-btn"
                  onClick={tools.translate}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  style={{
                    color: translationMode !== 'off' ? 'var(--anx-primary)' : undefined,
                    backgroundColor: translationMode !== 'off' ? 'var(--anx-primary-container)' : undefined,
                  }}
                  title="双语翻译与平行对照"
                >
                  <Languages size={19} />
                </button>
                {showTranslateMenu && (
                  <div
                    className="anx-panel absolute left-0 top-full z-40 max-h-[60dvh] w-52 max-w-full space-y-1 overflow-y-auto p-2 text-[12.5px] shadow-xl"
                    style={{ color: 'var(--anx-on-surface)' }}
                  >
                    <div className="px-2 py-1 text-[11px] font-semibold opacity-65">翻译对照模式</div>
                    <div className="space-y-1 px-2 text-xs">
                      {bilingual.profile && (
                        <p data-testid="translation-destination">
                          云库 · {serviceName(bilingual.profile.provider)} · {bilingual.profile.sourceLang} →{' '}
                          {bilingual.profile.targetLang}
                          {bilingual.profile.host && (
                            <span className="block break-all">{bilingual.profile.host}</span>
                          )}
                        </p>
                      )}
                      {bilingual.fullService && <p>云库中的旧版服务选择 · {bilingual.fullService}</p>}
                      <p className="opacity-75">{bilingual.message}</p>
                      <PreferenceConflicts group="books" fields={bilingual.bookConflicts} book={book} />
                      <PreferenceConflicts group="translation" fields={bilingual.conflicts} />
                    </div>
                    {(
                      [
                        ['off', '关闭翻译'],
                        ['parallel', '平行双语'],
                        ['bilingual', '逐段双语'],
                        ['translation-only', '仅显示译文'],
                        ['sentence', '逐句双语'],
                      ] as Array<[FoliateTranslationMode, string]>
                    ).map(([m, label]) => (
                      <button
                        key={m}
                        type="button"
                        data-testid={`epub-translate-mode-${m}`}
                        disabled={m !== 'off' && (!bilingual.profile || (bilingual.disabled && !cachedOnly))}
                        onClick={() => {
                          bilingual.choose(m);
                          setShowTranslateMenu(false);
                        }}
                        className="flex w-full items-center justify-between rounded-lg px-2.5 py-1.5 text-left hover:opacity-85"
                        style={{
                          backgroundColor:
                            translationMode === m ? 'var(--anx-primary-container)' : 'transparent',
                          color:
                            translationMode === m
                              ? 'var(--anx-on-primary-container)'
                              : 'var(--anx-on-surface)',
                        }}
                      >
                        <span>{label}</span>
                        {m === bilingual.preferred && <small>本书偏好</small>}
                      </button>
                    ))}
                    <label className="flex items-center gap-2 p-2">
                      <input
                        type="checkbox"
                        checked={stacked}
                        onChange={(e) => setStacked(e.target.checked)}
                      />
                      窄屏上下对照
                    </label>
                    <small className="block px-2 opacity-70">取消后，窄屏点句查看译文。</small>
                    {cachedOnly && !bilingual.disabled && (
                      <button
                        className="w-full rounded-xl bg-[var(--anx-primary-container)] p-2"
                        onClick={() => {
                          bilingual.choose(translationMode, true);
                          setShowTranslateMenu(false);
                        }}
                      >
                        继续翻译未缓存内容
                      </button>
                    )}
                    <label className="block p-2">
                      本书下次打开时
                      <select
                        className="mt-1 w-full rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2"
                        aria-label="本书下次打开时"
                        disabled={!bilingual.profile}
                        value={resume}
                        onChange={(e) => bilingual.setResume(e.target.value as typeof resume)}
                      >
                        <option value="manual">手动开启</option>
                        <option value="cached">仅显示已有缓存</option>
                        <option value="automatic" disabled={bilingual.disabled}>
                          自动恢复翻译
                        </option>
                      </select>
                    </label>
                    <button
                      className="px-2.5 py-1.5"
                      onClick={() => {
                        void bilingual.clear();
                        setShowTranslateMenu(false);
                      }}
                    >
                      清除本书翻译缓存
                    </button>
                    <div className="my-1 h-px" style={{ backgroundColor: 'var(--anx-outline-variant)' }} />
                    <button
                      type="button"
                      data-testid="epub-glossary-btn"
                      onClick={() => {
                        setShowTranslateMenu(false);
                        setShowGlossary(true);
                      }}
                      className="flex w-full items-center gap-1.5 rounded-lg px-2.5 py-1.5 text-left hover:opacity-85"
                    >
                      <BookMarked size={14} style={{ color: 'var(--anx-primary)' }} />
                      本书译名表
                    </button>
                  </div>
                )}
                <button
                  type="button"
                  onClick={tools.focus}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  style={{
                    color: readingFocus ? 'var(--anx-primary)' : undefined,
                  }}
                  title="聚焦阅读"
                  aria-pressed={readingFocus}
                >
                  <Focus size={19} />
                </button>
                <button
                  type="button"
                  onClick={tools.search}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  title="书内搜索"
                >
                  <Search size={19} />
                </button>
                <button
                  type="button"
                  data-testid="epub-ai-btn"
                  onClick={tools.ai}
                  className="relative flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  style={{
                    color: sidePanel === 'ai' ? 'var(--anx-primary)' : undefined,
                    backgroundColor: sidePanel === 'ai' ? 'var(--anx-primary-container)' : undefined,
                  }}
                  title="书内 AI 对话"
                >
                  <Sparkles size={19} />
                  <ReplyBadge turn={replyAlert} />
                </button>
                <button
                  type="button"
                  onClick={tools.notes}
                  className="relative flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  title="笔记与想法"
                >
                  <MessageSquare size={19} />
                  {conflictCount > 0 && (
                    <span className="absolute right-1.5 top-1.5 h-2.5 w-2.5 rounded-full bg-amber-500" />
                  )}
                </button>
                <button
                  type="button"
                  data-testid="epub-tts-btn"
                  onClick={tools.tts}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  style={{
                    color: showTtsBar ? 'var(--anx-primary)' : undefined,
                    backgroundColor: showTtsBar ? 'var(--anx-primary-container)' : undefined,
                  }}
                  title="TTS 语音朗读"
                >
                  <Volume2 size={19} />
                </button>
                <button
                  type="button"
                  onClick={tools.style}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  title="排版与主题"
                >
                  <SlidersHorizontal size={19} />
                </button>
                <button
                  type="button"
                  onClick={tools.toc}
                  className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                  title="目录与书签"
                >
                  <List size={20} />
                </button>
                {bookMenu.button}
              </div>
            </header>
          )}

          {chromeVisible && sidePanel !== 'thought' && (
            <AnnotationDrafts
              book={book}
              onPresenceChange={onDrafts}
              onThought={(anchor) => {
                if (selection) closeSelection();
                setThoughtAnchor(anchor);
                setSidePanel('thought');
              }}
            />
          )}

          {(notice || translationError) && (
            <div
              role="alert"
              className="anx-panel mx-auto flex w-fit items-center justify-between gap-2 p-2 text-sm"
            >
              <span>{notice || translationError}</span>
              <button
                aria-label="关闭提示"
                onClick={() => {
                  setNotice('');
                  setTranslationError('');
                }}
              >
                <X size={16} />
              </button>
            </div>
          )}
        </div>
        {/* Foliate-js Same-Origin Iframe */}
        <div className="relative flex-1 overflow-hidden">
          {!pageReady && (
            <OpeningStatus key={frameToken} stage={initialFrameUrl ? stage : '正在读取替换规则…'} error={frameError?.message}
              retry={() => retry({ version: book.fileSha256, recovery, cfi: reload ? readingPosition.current?.cfi : undefined })}
              recovery={frameError?.code === 'ANX_POSITION_UNAVAILABLE' ? {
                label: returnToSaved ? '返回原进度' : '从头打开',
                open: () => retry({ version: book.fileSha256, recovery: returnToSaved ? 'saved' : 'start' }),
              } : undefined}
              exit={exit} />
          )}
          {initialFrameUrl && (
            <iframe
              ref={iframeRef}
              data-epub-controls
              data-parallel={paired || undefined}
              key={reload}
              src={initialFrameUrl}
              onLoad={(event) => {
                if (!frameStarted(event.currentTarget)) {
                  opening.drop();
                  setFrameError({ message: '未能加载阅读器，请检查连接后重试。' });
                }
              }}
              title={book?.title ?? 'Anx Reader'}
              className="h-full w-full border-0"
            />
          )}

          {pageReady && !footnote && (
            <ReadingInfoBars info={styleCfg.readingInfo} location={location} title={book.title} />
          )}
          {pageReady && !native && !footnote && !selection && !showTranslateMenu && (
            <EpubEdge pointerRef={nav.pointer} />
          )}
          {selection && (
            <EpubSelectionMenu
              key={JSON.stringify([selection.cfi, selection.text, selection.footnote])}
              original={selection}
              fileSha256={book.fileSha256}
              bookKey={bookKey}
              bridge={bridgeRef.current}
              rules={rules}
              labels={prefs.showActionLabels}
              marks={marks}
              backRef={selectionBack}
              close={closeSelection}
              thought={handleOpenThoughtForSelection}
              mark={handleHighlightSelection}
              ask={({ text, cfi }) => {
                setAiQuote({ text, cfi, chapter: location?.chapterTitle, href: location?.chapterHref, currentCfi: location?.cfi });
                setSidePanel('ai');
                closeSelection();
              }}
              share={({ text }) => {
                setShareQuote(text);
                closeSelection();
              }}
              replace={({ text }) => {
                setRuleTarget(undefined);
                setRuleSelection(text);
                setRulesTab('replacements');
                setSidePanel('rules');
                closeSelection();
              }}
              stage={({ cfi, text }) => {
                stagePassage(
                  notePassage(book, { cfi, content: text, chapter: location?.chapterTitle ?? '' }),
                );
                notify('已暂存选文，可在想法中添加出处。刷新页面后清空。');
                closeSelection();
              }}
            />
          )}
        </div>

        {/* Bottom Progress & Page Turn Bar */}
        {chromeVisible && !native && (
          <footer
            {...nav.toolbarProps}
            className="absolute inset-x-0 bottom-0 z-20 flex h-14 items-center gap-3 border-t px-4"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <button
              type="button"
              onClick={nav.rtl ? next : prev}
              className="flex size-11 shrink-0 items-center justify-center rounded-full hover:opacity-75"
              title={nav.rtl ? '下一页 (←)' : '上一页 (←)'}
            >
              <ChevronLeft size={20} />
            </button>
            <EpubProgressSlider location={location} initial={book.readingPercentage ?? 0} seek={seek} />
            <button
              type="button"
              onClick={nav.rtl ? prev : next}
              className="flex size-11 shrink-0 items-center justify-center rounded-full hover:opacity-75"
              title={nav.rtl ? '上一页 (→)' : '下一页 (→)'}
            >
              <ChevronRight size={20} />
            </button>
          </footer>
        )}
      </div>

      {picker.picker}
      {reference && (
        <ReferencePane
          inert={overlay.active}
          key={JSON.stringify([
            reference.bookKey,
            reference.filePath,
            reference.fileSha256,
            source?.revision,
          ])}
          sharedOutline={sameEdition(book, reference) ? (outline ?? null) : undefined}
          passage={source?.passage}
          onOpenReference={openNoteReference}
          book={reference}
          fallback={
            reference.bookKey === bookKey
              ? location?.cfi || book.lastReadPosition
              : reference.lastReadPosition
          }
          cfg={readerStyleCfg}
          fontUrl={fontUrl}
          backRef={referenceBack}
          activeSelection={activeSelection}
          onActivity={recordActivity}
          onBack={closeLayer}
          onChange={picker.change}
          onClose={() => setReference(undefined)}
          onContinue={(current, cfi) => {
            setReference(undefined);
            setSidePanel('none');
            if (current.bookKey === bookKey) {
              requestAnimationFrame(() => void bridgeRef.current?.goToCfi(cfi, true));
            } else {
              queryClient.setQueryData(['book', current.bookKey], current);
              const params = new URLSearchParams({ cfi, sha: current.fileSha256 || '' });
              navigate('/read/' + encodeURIComponent(current.bookKey) + '?' + params);
            }
          }}
        />
      )}

      {/* Collapsible Right Side Panel (TOC / Notes / Search / Style / Thought Thread) */}
      {overlay.backdrop}
      {sidePanel !== 'none' && (
        <aside
          {...overlay.props}
          data-chat-layout={sidePanel === 'ai' ? chatPanel.layout : undefined}
          className={
            sidePanel === 'ai'
              ? chatPanel.className
              : `absolute inset-y-0 right-0 z-30 flex h-full w-full max-w-[360px] shrink-0 flex-col border-l shadow-xl ${reference ? '' : 'min-[840px]:static min-[840px]:w-[340px]'}`
          }
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
            color: 'var(--anx-on-surface)',
            ...(sidePanel === 'ai' && !overlay.sheet ? chatPanel.style : {}),
          }}
        >
          {sidePanel === 'thought' && thoughtAnchor && (
            <ThoughtThreadPanel
              key={JSON.stringify([bookKey, thoughtAnchor.cfi, thoughtAnchor.legacyDraftId])}
              bookKey={bookKey}
              version={draftVersion(book)}
              fileSha256={fileSha256}
              bookTitle={book.title}
              onNotes={() => setSidePanel('notes')}
              legacyDraftId={thoughtAnchor.legacyDraftId}
              focusNoteKey={thoughtAnchor.focusNoteKey}
              focusThought={replyFocus?.thoughtId}
              anchorCfi={thoughtAnchor.cfi}
              anchorQuote={thoughtAnchor.quote}
              chapterTitle={thoughtAnchor.chapter}
              notes={notes}
              onClose={closePanel}
              onJumpToCfi={(cfi) => {
                if (overlay.active) setSidePanel('none');
                void bridgeRef.current?.call('showBookPassage', cfi, thoughtAnchor.quote).catch(() => {});
              }}
              onOpenReference={openNoteReference}
              {...thoughtActions}
            />
          )}

          {sidePanel === 'toc' && (
            <TocPanel
              toc={alternateToc ?? toc}
              discussions={notes}
              showCounts={notePreferences.values.showThoughtCounts !== false}
              resolveChapter={async (href) => bridgeRef.current?.call<string>('resolveTocLocation', href)}
              openChapter={(anchor) => {
                setThoughtAnchor(anchor);
                setSidePanel('thought');
              }}
              onRules={(kind) => {
                setRuleTarget(undefined);
                setRulesTab(kind);
                setRuleSelection('');
                setSidePanel('rules');
              }}
              bookmarks={notes.filter((n) => n.type === 'bookmark' && !n.isDeleted).sort(compareBookmarks)}
              currentHref={location?.chapterHref}
              onClose={() => setSidePanel('none')}
              onJumpHref={(href) => {
                if (reference || window.innerWidth < 840) setSidePanel('none');
                void bridgeRef.current?.goToHref(href);
              }}
              onJumpCfi={(cfi) => {
                if (reference || window.innerWidth < 840) setSidePanel('none');
                void bridgeRef.current?.goToCfi(cfi, true);
              }}
            />
          )}

          {sidePanel === 'notes' && (
            <BookNotesPanel
              book={book}
              view={noteView}
              notes={notes}
              onClose={closePanel}
              onRead={(n) => {
                if (reference || overlay.active) setSidePanel('none');
                if (n.type === 'bookmark') void bridgeRef.current?.goToCfi(n.cfi, true);
                else void bridgeRef.current?.call('showBookPassage', n.cfi, n.content).catch(() => {});
              }}
              onDiscuss={(n) => {
                setThoughtAnchor({
                  cfi: n.cfi,
                  quote: n.content,
                  chapter: n.chapter,
                  focusNoteKey: n.noteKey,
                  fromNotes: true,
                });
                setSidePanel('thought');
              }}
            />
          )}

          {sidePanel === 'search' && (
            <div className="flex h-full flex-col">
              <div
                className="flex items-center justify-between border-b px-4 py-3"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                <span className="font-semibold text-[16px]">书内搜索</span>
                <button type="button" onClick={() => setSidePanel('none')}>
                  <X size={18} />
                </button>
              </div>
              <SemanticBookSearch
                key={JSON.stringify([bookKey, book.fileSha256])}
                bookKey={bookKey}
                sha={book.fileSha256}
                query={searchQuery}
                placeholder="输入原文关键词…"
                autoFocus
                change={(text) => {
                  if (searchTerm.current) void bridgeRef.current?.clearSearch().catch(() => {});
                  searchTerm.current = '';
                  setSearchProgress(1);
                  setSearchResults([]);
                  setSearchFailed(false);
                  setSearchQuery(text);
                }}
                search={handleRunSearch}
                ask={(quotes) => {
                  setAiQuote(null);
                  setSearchQuotes(quotes);
                  setSidePanel('ai');
                }}
                resolve={(hit, term) => resolveTextHit(bridgeRef.current, hit, term)}
                matchCount={searchResults.reduce((count, group) => count + (group.subitems?.length ?? 0), 0)}
                open={(hit) => {
                  if (reference || window.innerWidth < 840) setSidePanel('none');
                  void bridgeRef.current?.goToCfi(hit.locator);
                }}
              >
                {(compact, checkbox) => <>
                  {searchFailed && <p role="alert">原文搜索未完成，请重试。</p>}
                  {!searchFailed && searchTerm.current && searchProgress === 1 && !searchResults.length && (
                    <p className="text-center text-sm opacity-75">未找到匹配文字。</p>
                  )}
                  {searchProgress < 1 && (
                    <div className="px-4 text-[12px] opacity-70">
                      检索进度 {Math.round(searchProgress * 100)}%…
                    </div>
                  )}
                  <div className="space-y-2">
                    {(compact ? searchResults.slice(0, 1) : searchResults).map((group, gi) => (
                      <div key={gi}>
                        {group.label && (
                          <div
                            className="mb-1 px-1 font-semibold text-[12px]"
                            style={{ color: 'var(--anx-primary)' }}
                          >
                            {group.label}
                          </div>
                        )}
                        {group.subitems?.slice(0, compact ? 2 : undefined).map((item, si) => (
                          <div key={si} className="flex min-w-0 items-stretch">
                          {fileSha256 && checkbox(textChoice(bridgeRef.current, group.label || book.title,
                            item.cfi, item.excerpt?.match))}
                          <button
                            type="button"
                            onClick={() => setSearchPreview({ label: group.label, hit: item })}
                            className="mb-1.5 w-full rounded-xl border p-2.5 text-left text-[13px] leading-relaxed hover:opacity-90"
                            style={{
                              borderColor: 'var(--anx-outline-variant)',
                              backgroundColor: 'var(--anx-surface)',
                            }}
                          >
                            <span>{item.excerpt?.pre}</span>
                            <mark className="rounded bg-amber-300/60 px-0.5 text-inherit">
                              {item.excerpt?.match}
                            </mark>
                            <span>{item.excerpt?.post}</span>
                          </button>
                          </div>
                        ))}
                      </div>
                    ))}
                  </div>
                  {searchPreview && (
                    <SearchPreview
                      title={searchPreview.label || book.title}
                      onClose={() => setSearchPreview(undefined)}
                      onRead={() => {
                        if (reference || window.innerWidth < 840) setSidePanel('none');
                        void bridgeRef.current?.goToCfi(searchPreview.hit.cfi);
                      }}
                    >
                      {searchPreview.hit.excerpt?.pre}
                      <mark>{searchPreview.hit.excerpt?.match}</mark>
                      {searchPreview.hit.excerpt?.post}
                    </SearchPreview>
                  )}
                </>}
              </SemanticBookSearch>
            </div>
          )}

          {sidePanel === 'style' && (
            <StyleControls
              style={style}
              fontLoadStatus={readerFont.status}
              onRetryFont={readerFont.retry}
              onClose={() => setSidePanel('none')}
            />
          )}
          {sidePanel === 'rules' && (
            <div className="h-full overflow-auto p-4">
              <div className="mb-4 flex items-center justify-between">
                <strong>阅读规则</strong>
                <button aria-label="返回目录" onClick={() => setSidePanel('toc')}>
                  <X size={18} />
                </button>
              </div>
              <ReadingRulesPanel
                start={rulesTab}
                targetId={ruleTarget}
                bookKey={bookKey}
                bridge={bridgeRef.current}
                selection={ruleSelection}
                outline={outline}
                onOutline={(next) => {
                  try {
                    setOutline(next);
                  } catch {
                    setNotice(book.fileSha256 ? '未能保存本书目录，请检查云库连接。' : '尚未核对原件版本，不能保存分章目录。');
                    return;
                  }
                  setSidePanel('toc');
                }}
              />
            </div>
          )}

          {sidePanel === 'ai' && book && (
            <InBookAiPanel
              focusTurn={replyFocus}
              readingVisit={readingVisit}
              initialSession={initialSession}
              capturePage={(signal) => captureReadingPage(iframeRef.current, signal)}
              format={book.format}
              fileSha256={book.fileSha256}
              key={bookKey}
              bookKey={bookKey}
              bookTitle={book.title}
              chapterTitle={location?.chapterTitle ?? ''}
              currentCfi={location?.cfi ?? book.lastReadPosition ?? ''}
              initialQuotes={searchQuotes}
              initialQuote={aiQuote?.text}
              initialQuoteCfi={aiQuote?.cfi}
              chapterHref={location?.chapterHref}
              initialQuoteChapter={aiQuote?.chapter}
              initialQuoteHref={aiQuote?.href}
              initialQuotePosition={aiQuote?.currentCfi}
              onQuoteReady={() => { setAiQuote(null); setSearchQuotes(undefined); }}
              getChapterText={async (limit, origin) => {
                if (origin?.chapterHref && bridgeRef.current) {
                  return (await epubChapter(bridgeRef.current, origin.chapterHref, alternateToc ?? toc, limit))?.text ?? '';
                }
                if (origin && bridgeRef.current && origin.currentCfi) {
                  return (await epubChapter(bridgeRef.current, undefined, alternateToc ?? toc, limit, origin.currentCfi)).text;
                }
                if (origin) return '';
                return (await currentChapter?.(limit))?.text ?? '';
              }}
              onJumpToLocator={(locator) => {
                if (reference || window.innerWidth < 840) setSidePanel('none');
                if (locator.startsWith('epubcfi(')) {
                  void bridgeRef.current?.goToCfi(locator);
                } else {
                  void bridgeRef.current?.goToHref(locator);
                }
              }}
              onSaveAsThought={async (p) => {
                await api.createNote(bookKey, {
                  fileSha256,
                  type: 'thought',
                  isAi: true,
                  cfi: p.cfi || location?.cfi || '',
                  content: p.content,
                  chapter: p.chapter ?? location?.chapterTitle ?? '',
                  color: '66CCFF',
                  readerNote: p.readerNote,
                });
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
              }}
              onClose={() => setSidePanel('none')}
            />
          )}
        </aside>
      )}

      {/* Floating TTS Read-Aloud Controller */}
      {renderSpeechBar && (
        <TtsControlBar
          bookKey={bookKey}
          language={translationMode === 'off' || bilingual.profile?.scope !== bilingual.session.scope
            ? undefined
            : translationMode === 'translation-only' ? bilingual.profile.targetLang : bilingual.profile.sourceLang}
          closing={!showTtsBar}
          backRef={ttsBack}
          narrating={narrating}
          bridge={bridgeRef.current}
          onClose={() => setShowTtsBar(false)}
        />
      )}

      {/* Per-Book Translation Glossary Modal */}
      {showGlossary && book && (
        <GlossaryModal
          bookKey={bookKey}
          bookTitle={book.title}
          onClose={() => setShowGlossary(false)}
          onUpdated={resetTranslation}
        />
      )}

      {/* Share Excerpt Card Modal */}
      {shareQuote && book && (
        <ExcerptShareModal
          bookTitle={book.title}
          author={book.author}
          chapter={location?.chapterTitle ?? ''}
          quote={shareQuote}
          onClose={() => setShareQuote(null)}
        />
      )}

      {externalLink && (
        <div
          className="fixed inset-0 z-50 grid place-items-center bg-black/50 p-4"
          onClick={() => setExternalLink('')}
        >
          <div className="anx-panel max-w-full space-y-3 break-all p-4 text-[var(--anx-on-surface)]">
            <p>打开书中的外部链接？</p>
            <p>{externalLink}</p>
            <a target="_blank" rel="noreferrer" href={externalLink} onClick={nativeExternalLink}>
              打开链接
            </a>
            <button className="ml-4" onClick={() => setExternalLink('')}>
              取消
            </button>
          </div>
        </div>
      )}
      {zoomImage && (
        <div
          role="dialog"
          aria-label="插图预览"
          className="fixed inset-0 z-50 flex flex-col bg-black/90 text-white"
        >
          <div className="flex items-center justify-center gap-6 py-3">
            <button aria-label="缩小" className="size-10" onClick={() => setZoom(Math.max(1, zoom - 0.5))}>
              −
            </button>
            <button onClick={() => setZoom(1)}>{Math.round(zoom * 100)}%</button>
            <button aria-label="放大" className="size-10" onClick={() => setZoom(Math.min(5, zoom + 0.5))}>
              ＋
            </button>
            <button aria-label="关闭插图" className="size-10" onClick={() => setZoomImage(null)}>
              <X />
            </button>
          </div>
          <div className="min-h-0 flex-1 overflow-auto" onClick={() => setZoomImage(null)}>
            <img
              src={zoomImage}
              alt="插图预览"
              className="max-w-none object-contain"
              style={{ width: zoom * 100 + '%', height: zoom * 100 + '%' }}
              onClick={(e) => {
                e.stopPropagation();
                setZoom(zoom === 1 ? 2 : 1);
              }}
            />
          </div>
        </div>
      )}
    </div>
  );
}

export function TocPanel({
  toc,
  discussions,
  showCounts,
  resolveChapter,
  openChapter,
  bookmarks,
  currentHref,
  onClose,
  onJumpHref,
  onRules,
  onJumpCfi,
}: {
  toc: TocItem[];
  discussions?: CloudNote[];
  showCounts?: boolean;
  resolveChapter?: (href: string) => Promise<string | undefined>;
  openChapter?: (anchor: ThoughtAnchor) => void;
  bookmarks: CloudNote[];
  currentHref?: string;
  onClose: () => void;
  onJumpHref: (href: string) => void;
  onRules?: (kind: 'chapters' | 'replacements') => void;
  onJumpCfi: (cfi: string) => void;
}) {
  const [tab, setTab] = useState<'toc' | 'bookmarks'>('toc');

  const posts = useMemo(() => discussionIndex(discussions ?? []), [discussions]);
  const [closed, setClosed] = useState<Set<TocItem>>(() => new Set());
  const all = useMemo(() => {
    const rows: { item: TocItem; path: TocItem[] }[] = [];
    function visit(items: TocItem[], path: TocItem[]) {
      for (const item of items) {
        const next = [...path, item];
        rows.push({ item, path: next });
        if (item.subitems) visit(item.subitems, next);
      }
    }
    visit(toc, []);
    return rows;
  }, [toc]);
  const rows = useMemo(
    () =>
      !closed.size
        ? all
        : all.filter(({ path }) => !path.some((ancestor, i) => i + 1 < path.length && closed.has(ancestor))),
    [all, closed],
  );
  const current = useMemo(() => {
    if (!currentHref) return;
    const match =
      all.find(({ item }) => item.href === currentHref) ??
      all.find(({ item }) => item.href?.split('#')[0] === currentHref.split('#')[0]);
    const ancestor = match?.path.find((item) => closed.has(item));
    return ancestor ? all.find(({ item }) => item === ancestor) : match;
  }, [all, currentHref, closed]);
  const renderItem = ({ item, path }: (typeof all)[number], i: number, filtering = false) => {
    const children = !!item.subitems?.length;
    const open = !closed.has(item);
    const toggle = () =>
      setClosed((prev) => {
        const next = new Set(prev);
        if (next.has(item)) next.delete(item);
        else next.add(item);
        return next;
      });
    return (
      <div
        key={i}
        className="flex min-h-11 items-center rounded-xl text-sm"
        style={{
          paddingLeft: Math.min((path.length - 1) * 14, 70),
          background: item === current?.item ? 'var(--anx-primary-container)' : undefined,
        }}
      >
        {children && !filtering && (
          <button
            className="size-9 shrink-0"
            aria-label={(open ? '收起' : '展开') + item.label}
            aria-expanded={open}
            onClick={toggle}
          >
            {open ? '▾' : '▸'}
          </button>
        )}
        <button
          type="button"
          aria-current={item === current?.item ? 'location' : undefined}
          className="flex min-h-11 min-w-0 flex-1 items-center justify-between gap-2 px-3 py-2 text-left"
          disabled={!item.href && !children}
          onClick={item.href ? () => onJumpHref(item.href) : toggle}
        >
          <span className="break-words">{item.label}</span>
          {typeof item.startPercentage === 'number' && (
            <small className="opacity-60">{Math.round(item.startPercentage * 100)}%</small>
          )}
        </button>
        {discussions && resolveChapter && openChapter && (
          <ChapterDiscussion
            path={path}
            discussions={posts}
            visible={showCounts}
            resolve={resolveChapter}
            open={openChapter}
          />
        )}
      </div>
    );
  };
  return (
    <div className="flex h-full flex-col">
      <div
        className="flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="flex gap-2">
          <button
            type="button"
            onClick={() => setTab('toc')}
            className="rounded-lg px-2.5 py-1 font-semibold text-[14px]"
            style={{
              backgroundColor: tab === 'toc' ? 'var(--anx-primary-container)' : 'transparent',
            }}
          >
            目录 ({all.length})
          </button>
          <button
            type="button"
            onClick={() => setTab('bookmarks')}
            className="rounded-lg px-2.5 py-1 font-semibold text-[14px]"
            style={{
              backgroundColor: tab === 'bookmarks' ? 'var(--anx-primary-container)' : 'transparent',
            }}
          >
            书签 ({bookmarks.length})
          </button>
        </div>
        <button type="button" aria-label="关闭目录与书签" onClick={onClose}>
          <X size={18} />
        </button>
      </div>
      {onRules && tab === 'toc' && (
        <div className="flex justify-around border-b border-[var(--anx-outline-variant)] py-2 text-sm">
          <button onClick={() => onRules('chapters')}>分章设置</button>
          <button onClick={() => onRules('replacements')}>替换规则</button>
        </div>
      )}
      {tab === 'toc' ? (
        rows.length ? (
          <div className="flex min-h-0 flex-1 flex-col p-2">
            <FilteredChapters items={rows} all={all} label={({ item }) => item.label} current={current} render={renderItem} />
          </div>
        ) : (
          <div className="p-6 text-center text-[13px] opacity-60">暂无目录</div>
        )
      ) : (
        <div className="flex-1 overflow-y-auto overscroll-contain p-2">
          {bookmarks.length > 0 ? (
            bookmarks.map((bm) => (
              <div
                key={bm.noteKey}
                data-book-note={bm.noteKey}
                className="mb-2 flex items-center rounded-xl border pr-1 text-[13px]"
                style={{
                  borderColor: 'var(--anx-outline-variant)',
                  backgroundColor: 'var(--anx-surface)',
                }}
              >
                <button
                  type="button"
                  onClick={() => onJumpCfi(bm.cfi)}
                  className="min-w-0 flex-1 p-3 text-left"
                >
                  <div className="flex justify-between gap-2 font-medium">
                    <span className="truncate">{bm.chapter || '书签'}</span>
                    <span className="shrink-0 tabular-nums">{bookmarkLabel(bm.color)}</span>
                  </div>
                  <div className="mt-1 line-clamp-2 opacity-75">{bm.content}</div>
                </button>
                <BookmarkDeleteButton note={bm} />
              </div>
            ))
          ) : (
            <div className="p-6 text-center text-[13px] opacity-60">暂无书签</div>
          )}
        </div>
      )}
    </div>
  );
}
