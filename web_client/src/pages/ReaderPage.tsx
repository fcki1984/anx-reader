import { useBookNoteScroll, useReaderExit } from '../reader/readerReturn';
import { useReaderOverlay, useSpeechBar } from '../reader/useReaderOverlay';
import { ChapterList } from '../reader/ChapterList';
import { ChapterDiscussion, discussionIndex } from '../reader/ChapterDiscussion';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { isIndependentNote } from '../reader/locators';
import { EpubSelectionMenu } from '../reader/EpubSelectionMenu';
import { useEpubThoughtActions } from '../reader/useEpubThoughtActions';
import { useReadingMarks } from '../reader/useReadingMarks';
import { pageTap, tapMap } from '../reader/readingPreferences';
import { ReadingInfoBars } from '../reader/ReadingInfo';
import { toFoliateAnnotations, useEpubAnnotations } from '../reader/useEpubAnnotations';
import { notePassage, stagePassage, type NoteReference } from '../reader/noteReference';
import { usePendingThoughts } from '../reader/usePendingThoughts';
import { displayEdits } from '../reader/displayRules';
import type { DisplayRule } from '../reader/replaceNodes';
import { useResolvedProgress } from '../reader/useResolvedProgress';
import { useReadingClock } from '../reader/useReadingClock';
import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  Bookmark,
  BookmarkCheck,
  BookMarked,
  Columns2,
  ChevronLeft,
  ChevronRight,
  Focus,
  Highlighter,
  Languages,
  List,
  MessageSquare,
  Search,
  SlidersHorizontal,
  Sparkles,
  Undo2,
  Volume2,
  X,
} from 'lucide-react';
import { useNavigate, useParams, useSearchParams } from 'react-router-dom';
import { useBookTranslation } from '../reader/useBookTranslation';
import { serviceName } from '../reader/translationPreferences';
import { useEpubStyle } from '../reader/useEpubStyle';
import { StyleControls } from '../reader/EpubStylePanel';
import { ReadingRulesPanel } from '../reader/ReadingRulesPanel';
import { useReaderBack } from '../reader/useReaderBack';
import { captureReadingPage } from '../reader/pageCapture';
import { ReferencePane, ReferencePicker } from '../reader/ReferencePane';
import { availableEpub } from '../reader/referencePosition';
import { outlineTree, type Outline } from '../reader/epubOutline';
import { api, bookFileUrl, libraryStorageKey } from '../api/client';
import type { CloudBook, CloudNote, CloudSyncEvent } from '../api/types';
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
import { PdfReaderView } from '../reader/PdfReaderView';
import { buildReaderFrameUrl, toFoliateStylePayload } from '../reader/readerStyle';
import { AnnotationDrafts, draftVersion, type ThoughtAnchor } from '../reader/AnnotationDrafts';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { TtsControlBar } from '../reader/TtsControlBar';
import { useAnxTheme } from '../theme/ThemeContext';

type SidePanel = 'none' | 'toc' | 'notes' | 'search' | 'style' | 'thought' | 'ai' | 'rules';

interface RemoteProgressBanner {
  sourceName: string;
  cfi: string;
  percentage: number;
  chapterTitle?: string;
}

interface ReaderPageProps {
  latestRemoteEvent: CloudSyncEvent | null;
}

export function ReaderPage({ latestRemoteEvent }: ReaderPageProps) {
  const { bookKey: rawKey } = useParams();
  const [searchParams] = useSearchParams();
  const bookKey = rawKey ? decodeURIComponent(rawKey) : '';
  const initialCfiParam = searchParams.get('cfi');
  const exit = useReaderExit();

  const bookQuery = useQuery({
    queryKey: ['book', bookKey],
    queryFn: () => api.getBook(bookKey),
    enabled: Boolean(bookKey),
    // A cached book may predate a different device's last page turn.
    refetchOnMount: 'always',
  });

  if (bookQuery.isLoading || (!bookQuery.isFetchedAfterMount && bookQuery.isFetching)) {
    return (
      <div className="anx-surface flex h-full items-center justify-center text-[14px] opacity-70">
        正在加载书籍信息…
      </div>
    );
  }

  const book = bookQuery.data;
  if (!book) {
    return (
      <div className="anx-surface flex h-full flex-col items-center justify-center gap-3">
        <div className="font-semibold text-[16px]">未找到该书籍</div>
        <button
          type="button"
          onClick={exit.leave}
          className="rounded-xl px-4 py-2 text-[13.5px] font-medium"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          {exit.label}
        </button>
      </div>
    );
  }

  const expectedVersion = searchParams.get('sha');
  if ((expectedVersion && expectedVersion !== book.fileSha256) || !book.hasFile || book.isDeleted) {
    return (
      <div role="alert" className="anx-surface grid h-full place-content-center gap-4 p-5 text-center">
        {book.isDeleted
          ? '这本书已移入最近删除。'
          : !book.hasFile
            ? '云库中缺少这本书的原件。'
            : '原件版本已变化，无法按原引文定位。'}
        <button className="rounded-xl bg-[var(--anx-primary-container)] p-3" onClick={exit.leave}>
          {exit.label}
        </button>
      </div>
    );
  }
  const fmt = book.format.toLowerCase();
  if (fmt === 'pdf') {
    return (
      <PdfReaderView
        key={JSON.stringify([bookKey, draftVersion(book)])}
        book={book}
        initialCfiParam={initialCfiParam}
        latestRemoteEvent={latestRemoteEvent}
      />
    );
  }
  if (fmt === 'cbz') {
    return (
      <ComicReaderView
        key={bookKey}
        book={book}
        initialCfiParam={initialCfiParam}
        latestRemoteEvent={latestRemoteEvent}
      />
    );
  }
  return (
    <EpubReaderView
      key={bookKey + ':' + book.fileSha256}
      book={book}
      initialCfiParam={initialCfiParam}
      latestRemoteEvent={latestRemoteEvent}
    />
  );
}

function EpubReaderView({
  book,
  initialCfiParam,
  latestRemoteEvent,
}: {
  book: CloudBook;
  initialCfiParam: string | null;
  latestRemoteEvent: CloudSyncEvent | null;
}) {
  const bookKey = book.bookKey;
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
  const [ruleSelection, setRuleSelection] = useState('');
  const [rulesTab, setRulesTab] = useState<'chapters' | 'replacements'>('replacements');
  const [ruleTarget, setRuleTarget] = useState<string>();
  const [ruleParams, setRuleParams] = useSearchParams();
  const [reload, setReload] = useState(0);
  const [currentBookmark, setCurrentBookmark] = useState('');
  const [notice, setNotice] = useState('');
  const [externalLink, setExternalLink] = useState('');
  const [zoom, setZoom] = useState(1);
  const outlineKey = libraryStorageKey('epub-outline:' + JSON.stringify([bookKey, book.fileSha256]));
  const [outline, setOutline] = useState<Outline | undefined>(() => {
    try {
      const o = JSON.parse(localStorage.getItem(outlineKey) ?? 'null');
      return o?.rows?.length ? o : undefined;
    } catch {
      return undefined;
    }
  });
  const alternateToc = useMemo(() => outline && outlineTree(outline.rows), [outline]);
  const [translationError, setTranslationError] = useState('');
  const [toolbar, setToolbar] = useState<'default' | 'open' | 'hidden'>('default');
  const chromeVisible = toolbar !== 'hidden';
  const [choosingReference, setChoosingReference] = useState(false);
  const [reference, setReference] = useState<CloudBook>();
  const [source, setSource] = useState<{ passage: NoteReference; revision: number }>();
  const [requestedPanel, setSidePanel] = useState<SidePanel>('none');
  const chatPanel = useReaderChatLayout(requestedPanel === 'ai', !!reference);
  const overlay = useReaderOverlay(requestedPanel, 840, chatPanel.layout === 'popup', () => setSidePanel('none'));
  const { panel: sidePanel, blocked } = overlay;
  const noteScroll = useBookNoteScroll();
  const [toc, setToc] = useState<TocItem[]>([]);
  const [location, setLocation] = useState<RelocatedPayload | null>(null);
  const originalHeading = useRef<Partial<RelocatedPayload>>({});
  const [pageReady, setPageReady] = useState(false);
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
  const [frameError, setFrameError] = useState<string | null>(null);
  const [selection, setSelection] = useState<SelectionPayload | null>(null);
  const hasSelection = useRef(false);
  hasSelection.current = !!selection;
  const marks = useReadingMarks();
  const selectionBack = useRef<() => boolean>(null);
  const closeSelection = () => {
    setSelection(null);
    void bridgeRef.current?.clearSelection();
  };
  const tapConfig = useRef(styleCfg);
  tapConfig.current = styleCfg;
  const [thoughtAnchor, setThoughtAnchor] = useState<ThoughtAnchor | null>(null);
  const [shareQuote, setShareQuote] = useState<string | null>(null);
  const [zoomImage, setZoomImage] = useState<string | null>(null);
  const [readingFocus, setReadingFocus] = useState(false);

  // Search state
  const [searchQuery, setSearchQuery] = useState('');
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
  const [aiQuote, setAiQuote] = useState<{ text: string; cfi: string } | null>(null);
  const ttsBack = useRef<() => void>(null);
  const referenceBack = useRef<() => void>(null);
  const [footnote, setFootnote] = useState(false);
  const closeLayer = useReaderBack(
    choosingReference && (() => setChoosingReference(false)),
    zoomImage && (() => setZoomImage(null)),
    externalLink && (() => setExternalLink('')),
    shareQuote && (() => setShareQuote(null)),
    showGlossary && (() => setShowGlossary(false)),
    showTranslateMenu && (() => setShowTranslateMenu(false)),
    showTtsBar && (() => ttsBack.current?.()),
    requestedPanel !== 'none' && (() => setSidePanel('none')),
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
    reference && (() => referenceBack.current?.()),
    toolbar === 'open' && (() => setToolbar('hidden')),
  );

  // Real-time remote progress banner & undo stack
  const [remoteBanner, setRemoteBanner] = useState<RemoteProgressBanner | null>(null);
  const [undoPosition, setUndoPosition] = useState<RelocatedPayload | null>(null);

  const notesQuery = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
    enabled: Boolean(bookKey),
  });

  const rules = useCallback(async () => {
    try {
      return (
        await queryClient.fetchQuery({
          queryKey: ['readingData', 'replacements'],
          queryFn: () => api.listReadingData<DisplayRule>('replacements'),
          staleTime: 60000,
          retry: false,
        })
      ).items;
    } catch {
      return [];
    }
  }, [queryClient]);
  const translate = useCallback(
    async (texts: string[]) => {
      const active = translationRef.current;
      const lines: string[] = [];
      for (let i = 0; i < texts.length; i += 32) {
        if (active.mode === 'off' || !active.scope || translationRef.current !== active)
          return texts.map(() => '');
        const result = await api
          .translateTexts({
            texts: texts.slice(i, i + 32),
            bookKey,
            cachedOnly: active.cachedOnly,
            scope: active.scope,
            sourceLang: active.sourceLang,
            targetLang: active.targetLang,
          })
          .catch((e) => {
            if (e.status === 409 && translationRef.current === active) resetTranslation();
            throw e;
          });
        lines.push(...result.translations);
      }
      for (const [i, text] of await displayEdits(lines, await rules(), bookKey, true))
        if (lines[i]) lines[i] = text || '\u200b';
      return lines;
    },
    [rules, bookKey, translationRef, resetTranslation],
  );

  const notes = usePendingThoughts(notesQuery.data?.notes ?? [], bookKey);
  const thoughtActions = useEpubThoughtActions(bookKey, notes);
  const notePreferences = useSharedPreferences('notes');
  const latestLocationRef = useRef<RelocatedPayload | null>(null);
  // Keep the original reading anchor (including the other device's percentage)
  // separate from the range that fits this screen after each layout.
  const readingPosition = useRef<RelocatedPayload | null>(
    book.lastReadPosition ? { cfi: book.lastReadPosition, percentage: book.readingPercentage } : null,
  );
  const lastSavedCfiRef = useRef(book.lastReadPosition);
  const restoring = useRef(false);
  const conflict = useRef(false);
  const pendingRemote = useRef(false);
  const lastEvent = useRef(latestRemoteEvent?.seq ?? 0);
  const progressTimerRef = useRef<number | null>(null);

  const flushProgress = useCallback(
    () => {
      const loc = readingPosition.current;
      if (conflict.current || restoring.current || pendingRemote.current || !bookKey ||
          !loc?.cfi || loc.cfi === lastSavedCfiRef.current) return;
      lastSavedCfiRef.current = loc.cfi;
      void api
        .updateProgress(bookKey, {
          lastReadPosition: loc.cfi,
          readingPercentage: Number.isFinite(loc.percentage) ? loc.percentage : 0,
          chapterTitle: loc.chapterTitle,
        })
        .catch(() => {
          if (lastSavedCfiRef.current === loc.cfi) lastSavedCfiRef.current = '';
        });
    },
    [bookKey],
  );

  const lastActivityRef = useReadingClock(bookKey, pageReady, flushProgress);
  const rememberPosition = useCallback((loc: RelocatedPayload) => {
    if (restoring.current || !loc.cfi) return;
    lastActivityRef.current = Date.now();
    readingPosition.current = loc;
    if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    progressTimerRef.current = window.setTimeout(flushProgress, 1500);
  }, [flushProgress, lastActivityRef]);

  const restorePosition = async (position: RelocatedPayload, save = false) => {
    if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    restoring.current = true;
    pendingRemote.current = false;
    setRemoteBanner(null);
    try {
      const target = await bridgeRef.current?.goToCfi(position.cfi);
      if (!target) throw Error();
      readingPosition.current = position;
      lastSavedCfiRef.current = save ? '' : position.cfi;
    } catch {
      setNotice('无法定位其他设备的进度。');
      setUndoPosition(null);
      return;
    } finally {
      restoring.current = false;
    }
    if (save) flushProgress();
  };
  const hasConflict = useResolvedProgress(bookKey, (cfi, percentage) => {
    setUndoPosition(null);
    void restorePosition({ cfi, percentage });
  }, pageReady);
  conflict.current = hasConflict;
  useEffect(
    () => () => {
      if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
    },
    [],
  );

  // Listen to SSE remote events for this book -> live progress jump notice
  useEffect(() => {
    if (!latestRemoteEvent || !bookKey || latestRemoteEvent.seq <= lastEvent.current) return;
    lastEvent.current = latestRemoteEvent.seq;
    for (const ch of latestRemoteEvent.changes) {
      if (
        ch.type === 'book.progress' &&
        ch.bookKey === bookKey &&
        ch.lastReadPosition
      ) {
        if (ch.lastReadPosition === (readingPosition.current ?? latestLocationRef.current)?.cfi) {
          pendingRemote.current = false;
          lastSavedCfiRef.current = ch.lastReadPosition;
          setRemoteBanner(null);
          continue;
        }
        pendingRemote.current = true;
        if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
        setRemoteBanner({
          sourceName: latestRemoteEvent.sourceName || '其他设备',
          cfi: ch.lastReadPosition,
          percentage: ch.readingPercentage ?? 0,
          chapterTitle: ch.chapterTitle,
        });
      }
    }
  }, [latestRemoteEvent, bookKey]);

  const notesRef = useEpubAnnotations(bridgeRef, pageReady, notes);

  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    let live = true;
    const cfi = notes.filter((n) => n.type === 'bookmark' && !n.isDeleted).map((n) => n.cfi);
    if (!cfi.length) {
      setCurrentBookmark('');
      return;
    }
    void bridgeRef.current
      .call<string>('__anxBookmark', cfi)
      .then((val) => {
        if (live) setCurrentBookmark(val);
      })
      .catch(() => {});
    return () => {
      live = false;
    };
  }, [notes, location?.cfi, pageReady]);
  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    let live = true;
    void bridgeRef.current
      .call<Partial<RelocatedPayload> | null>('__anxChapters', outline?.rows ?? [])
      .then((chapter) => {
        if (!live) return;
        if (chapter) setLocation((old) => old && { ...old, ...chapter });
        else setLocation((old) => old && { ...old, ...originalHeading.current });
      })
      .catch(() => {
        if (live) setNotice('无法定位分章目录，请恢复原目录。');
      });
    return () => {
      live = false;
    };
  }, [outline, pageReady]);
  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    void bridgeRef.current
      .readingFeatures(
        { convertChineseMode: styleCfg.convertChineseMode },
        (readingPosition.current ?? latestLocationRef.current)?.cfi,
      )
      .catch(() => {});
  }, [styleCfg.convertChineseMode, pageReady]);

  // WebKit can omit the session cookie on @font-face requests from blob
  // chapters. Fetch once in the signed-in page, then share a scoped blob URL.
  const fontRequest = styleCfg.fontPath
    ? style.fontOptions.find((f) => f.name === styleCfg.fontName)?.url ?? ''
    : '';
  const [font, setFont] = useState<{ request: string; url: string }>();
  useEffect(() => {
    if (!fontRequest) return;
    const controller = new AbortController();
    let url = '';
    void fetch(fontRequest, { credentials: 'same-origin', signal: controller.signal })
      .then(async (response) => {
        if (!response.ok) throw Error();
        const data = await response.blob();
        if (controller.signal.aborted) return;
        url = URL.createObjectURL(data);
        setFont({ request: fontRequest, url });
      })
      .catch(() => {
        if (!controller.signal.aborted) setNotice('无法读取所选字体，暂用系统字体。');
      });
    return () => {
      controller.abort();
      if (url) URL.revokeObjectURL(url);
    };
  }, [fontRequest]);
  const fontUrl = font?.request === fontRequest ? font.url : '';

  // Keep foliate style synchronized without reloading iframe
  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    const payload = toFoliateStylePayload(styleCfg, {
      fontUrl,
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion,
      isDark: tokens.isDark,
      eInk: prefs.eInk,
    });
    void bridgeRef.current.changeStyle(payload).catch(() => {});
  }, [styleCfg, fontUrl, tokens.paper, tokens.ink, reduceMotion, tokens.isDark, prefs.eInk, pageReady]);

  // Compute initial reader-frame URL ONCE when book first loads (subsequent style changes use changeStyle)
  const initialFrameUrl = useMemo(() => {
    if (!book || !book.hasFile) return null;
    const initialStyle = toFoliateStylePayload(styleCfg, {
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion,
      isDark: tokens.isDark,
      eInk: prefs.eInk,
    });
    return buildReaderFrameUrl({
      bookUrl: bookFileUrl(book),
      initialCfi:
        (reload && (readingPosition.current ?? latestLocationRef.current)?.cfi) ||
        (initialCfiParam?.startsWith('epubcfi(') ? initialCfiParam : book.lastReadPosition || ''),
      frameToken: frameTokenRef.current,
      // CSS is sent after the frame is ready. Keep user text out of URL logs.
      stylePayload: { ...initialStyle, customCSS: '' },
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [book?.bookKey, book?.fileSha256, initialCfiParam, reload]);

  const seekId = useRef(0);
  const seekSequence = useRef(0);
  // Mount FoliateBridge
  useEffect(() => {
    if (!initialFrameUrl) return;
    setFootnote(false);
    seekId.current = 0;
    const bridge = new FoliateBridge(() => iframeRef.current?.contentWindow ?? null, frameTokenRef.current, {
      onLoadEnd: ({ initialTarget }) => {
        setPageReady(true);
        const passage = exit.passage;
        if (!reload && initialTarget?.resolved && passage?.bookKey === bookKey &&
            passage.cfi === initialCfiParam && passage.content)
          void bridge.call('showBookPassage', passage.cfi, passage.content).catch(() => {});
        if (!reload && initialCfiParam?.startsWith('epubcfi(') && initialTarget?.resolved && latestLocationRef.current)
          rememberPosition({ ...latestLocationRef.current, cfi: initialCfiParam });
        if (
          !reload &&
          initialCfiParam &&
          !initialCfiParam.startsWith('epubcfi(') &&
          !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(initialCfiParam)
        )
          void bridge.goToHref(initialCfiParam).catch(() => setFrameError('未能打开引文章节'));
        setFrameError(null);
      },
      onSetToc: (items) => setToc(items),
      onReadingPosition: (loc) => {
        if ((loc.seekId ?? 0) >= seekId.current) rememberPosition(loc);
      },
      onRelocated: (loc) => {
        if ((loc.seekId ?? 0) < seekId.current) return;
        originalHeading.current = {
          chapterTitle: loc.originalTitle ?? loc.chapterTitle,
          chapterHref: loc.originalHref ?? loc.chapterHref,
        };
        latestLocationRef.current = loc;
        setLocation(loc);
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
      onClick: ({ x, y }) => {
        if (blocked.current || document.querySelector('dialog[open]')) return;
        setShowTranslateMenu(false);
        setSelection(null);
        if (hasSelection.current) {
          void bridge.clearSelection();
          return;
        }
        const action = pageTap(tapConfig.current, x, y);
        if (action === 2) {
          void bridge.prevPage();
        } else if (action === 1) {
          void bridge.nextPage();
        } else if (action === 3) {
          setToolbar((v) => v === 'hidden' ? 'open' : 'hidden');
        }
      },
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
        if (typeof res.process === 'number') {
          setSearchProgress(res.process);
        } else if (res.subitems?.length) {
          setSearchResults((prev) => [...prev, res]);
        }
      },
      onBookmark: async ({ remove, detail }) => {
        if (!bookKey) return;
        if (remove) {
          const existing = notesRef.current.find((n) => n.type === 'bookmark' && n.cfi === detail.cfi);
          if (existing) await api.deleteNote(existing.noteKey, existing.serverSeq, notesRef.current);
        } else {
          const fraction = bookmarkFraction(detail.percentage);
          if (fraction === undefined || !detail.cfi) {
            setNotice('暂时无法读取书签位置，请翻页后重试。');
            return;
          }
          await api.createNote(bookKey, {
            type: 'bookmark',
            cfi: detail.cfi,
            content: detail.content || '书签',
            chapter: latestLocationRef.current?.chapterTitle ?? '',
            color: String(fraction),
          });
        }
        void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
      },
      onKeyDown: ({ key }) => {
        if (key !== 'Escape' && (blocked.current || document.querySelector('dialog[open]'))) return;
        if (key === 'ArrowRight' || key === ' ') void bridge.nextPage();
        else if (key === 'ArrowLeft') void bridge.prevPage();
        else if (key === 'Escape') closeLayer();
      },
      onFrameError: ({ message }) => setFrameError(message),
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
          if (sentences?.length) {
            const lines = await translate(sentences);
            return lines.every(Boolean) ? lines : null;
          }
          return (await translate([text]))[0];
        } catch (e) {
          setTranslationError((e as Error).message);
          return null;
        }
      },
      onParallelMenu: () => {
        setToolbar((v) => v === 'hidden' ? 'open' : v);
        setShowTranslateMenu((v) => !v);
      },
      onParallelReturnTap: () => {
        setStacked(false);
      },
      onReplaceChapterText: async (input) => displayEdits(input, await rules(), bookKey),
    });
    bridgeRef.current = bridge;
    return () => {
      bridge.dispose();
      bridgeRef.current = null;
    };
  }, [
    initialFrameUrl,
    closeLayer,
    bookKey,
    rememberPosition,
    queryClient,
    rules,
    translate,
    setStacked,
  ]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (blocked.current || document.querySelector('dialog[open]')) return;
      const tag = (e.target as HTMLElement | null)?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON' && e.key === ' ') return;
      if (e.key === 'ArrowRight' || e.key === ' ') {
        e.preventDefault();
        void bridgeRef.current?.nextPage();
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        void bridgeRef.current?.prevPage();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  const handleHighlightSelection = async (selection: SelectionPayload, hexColor: string) => {
    await api.createNote(
      bookKey,
      {
        type: marks.markType,
        cfi: selection.cfi,
        content: selection.text,
        chapter: location?.chapterTitle ?? '',
        color: hexColor,
      },
      notes,
    );
    marks.rememberColor(hexColor);
    setSelection(null);
    void bridgeRef.current?.clearSelection();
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

  const handleRunSearch = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!searchQuery.trim() || !bridgeRef.current) return;
    setSearchResults([]);
    setSearchProgress(0);
    await bridgeRef.current.clearSearch();
    await bridgeRef.current.search(searchQuery.trim());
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

  return (
    <div
      className={`relative flex h-full w-screen overflow-hidden ${reference ? 'flex-col min-[640px]:landscape:flex-row min-[900px]:flex-row' : chatPanel.vertical ? 'flex-col' : ''}`}
      data-epub-reader
      data-reader-paper={activePaper}
      style={{ backgroundColor: activePaper, color: activeInk }}
    >
      {/* Main Reading Viewport */}
      <div inert={overlay.active} className="relative flex min-h-0 min-w-0 flex-1 flex-col" style={{ containerType: 'inline-size' }}>
        {/* Top Chrome Bar */}
        {chromeVisible && (
          <header
            onClickCapture={selection ? closeSelection : undefined}
            className="anx-reader-header z-20 flex min-h-14 shrink-0 items-center justify-between border-b px-3 backdrop-blur-md"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <div className="flex min-w-0 items-center gap-2">
              <button
                type="button"
                onClick={() => {
                  flushProgress();
                  exit.leave();
                }}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                aria-label={exit.label}
              >
                <ArrowLeft size={20} />
              </button>
              <div className="min-w-0">
                <div className="truncate font-semibold text-[15px]">{book?.title ?? '正在打开…'}</div>
                <div className="truncate text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                  {location?.chapterTitle || book?.author || ''}
                </div>
              </div>
              {availableEpub(book) && (
                <button
                  type="button"
                  title="并排阅读"
                  disabled={!pageReady}
                  className="ml-auto grid size-10 shrink-0 place-items-center rounded-full hover:opacity-75"
                  onClick={() => setChoosingReference(true)}
                >
                  <Columns2 size={19} />
                </button>
              )}
            </div>

            <div className="anx-reader-actions relative flex shrink-0 items-center gap-1">
              <button
                type="button"
                data-testid="epub-translate-btn"
                onClick={() => setShowTranslateMenu((v) => !v)}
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
                    {bilingual.profile && <p data-testid="translation-destination">
                      云库 · {serviceName(bilingual.profile.provider)} · {bilingual.profile.sourceLang} → {bilingual.profile.targetLang}
                      {bilingual.profile.host && <span className="block break-all">{bilingual.profile.host}</span>}
                    </p>}
                    {bilingual.fullService && <p>原生端 · {bilingual.fullService}</p>}
                    <p className="opacity-75">{bilingual.message}</p>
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
                      disabled={m !== 'off' && !bilingual.profile}
                      onClick={() => {
                        bilingual.choose(m);
                        setShowTranslateMenu(false);
                      }}
                      className="flex w-full items-center justify-between rounded-lg px-2.5 py-1.5 text-left hover:opacity-85"
                      style={{
                        backgroundColor:
                          translationMode === m ? 'var(--anx-primary-container)' : 'transparent',
                        color:
                          translationMode === m ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
                      }}
                    >
                      <span>{label}</span>
                      {m === bilingual.preferred && <small>本书偏好</small>}
                    </button>
                  ))}
                  <label className="flex items-center gap-2 p-2">
                    <input type="checkbox" checked={stacked} onChange={(e) => setStacked(e.target.checked)} />
                    窄屏上下对照
                  </label>
                  <small className="block px-2 opacity-70">取消后，窄屏点句查看译文。</small>
                  {cachedOnly && (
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
                      <option value="automatic">自动恢复翻译</option>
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
                data-testid="epub-tts-btn"
                onClick={() => {
                  setShowTtsBar((v) => !v);
                }}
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
                data-testid="epub-ai-btn"
                onClick={() => {
                  setAiQuote(null);
                  setSidePanel((p) => (p === 'ai' ? 'none' : 'ai'));
                }}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                style={{
                  color: sidePanel === 'ai' ? 'var(--anx-primary)' : undefined,
                  backgroundColor: sidePanel === 'ai' ? 'var(--anx-primary-container)' : undefined,
                }}
                title="书内 AI 伴读"
              >
                <Sparkles size={19} />
              </button>
              <button
                type="button"
                onClick={async () => {
                  const existing = notes.find(
                    (n) => n.type === 'bookmark' && !n.isDeleted && n.cfi === currentBookmark,
                  );
                  if (!existing) return void bridgeRef.current?.addBookmarkHere();
                  await api.deleteNote(existing.noteKey, existing.serverSeq, notesRef.current);
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                aria-pressed={!!currentBookmark}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                title="添加/移除书签"
              >
                {currentBookmark ? (
                  <BookmarkCheck size={20} style={{ color: 'var(--anx-primary)' }} />
                ) : (
                  <Bookmark size={20} />
                )}
              </button>
              <button
                type="button"
                onClick={() => {
                  const next = !readingFocus;
                  void bridgeRef.current
                    ?.setReadingFocus(next)
                    .then((active) => {
                      setReadingFocus(active);
                      if (next && !active) setNotice('此页没有可聚焦的段落。');
                    })
                    .catch(() => setNotice('无法开启阅读聚焦。'));
                }}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                style={{
                  color: readingFocus ? 'var(--anx-primary)' : undefined,
                }}
                title="阅读聚焦模式"
                aria-pressed={readingFocus}
              >
                <Focus size={19} />
              </button>
              <button
                type="button"
                onClick={() => setSidePanel((p) => (p === 'toc' ? 'none' : 'toc'))}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                title="目录与书签"
              >
                <List size={20} />
              </button>
              <button
                type="button"
                onClick={() => setSidePanel((p) => (p === 'search' ? 'none' : 'search'))}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                title="书内搜索"
              >
                <Search size={19} />
              </button>
              <button
                type="button"
                onClick={() => setSidePanel((p) => (p === 'notes' ? 'none' : 'notes'))}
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
                onClick={() => setSidePanel((p) => (p === 'style' ? 'none' : 'style'))}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                title="排版与主题"
              >
                <SlidersHorizontal size={19} />
              </button>
            </div>
          </header>
        )}

        {chromeVisible && sidePanel !== 'thought' && (
          <AnnotationDrafts
            book={book}
            onThought={(anchor) => {
              setSelection(null);
              void bridgeRef.current?.clearSelection();
              setThoughtAnchor(anchor);
              setSidePanel('thought');
            }}
          />
        )}

        {(notice || translationError) && (
          <div role="alert" className="flex items-center justify-between gap-2 p-2 text-sm">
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
        {/* Foliate-js Same-Origin Iframe */}
        <div className="relative flex-1 overflow-hidden">
          {/* Showing another device's progress must never re-paginate the book. */}
        {/* Real-time Remote Progress Jump Notice (SSE) */}
        {remoteBanner && !hasConflict && (
          <div
            className="absolute inset-x-2 top-2 z-30 mx-auto flex w-fit max-w-[min(36rem,calc(100%-1rem))] items-center gap-3 rounded-full border px-4 py-2 text-[13px] shadow-md"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-primary)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <span className="min-w-0 truncate">
              来自 <strong>{remoteBanner.sourceName}</strong> 的更新进度：
              {remoteBanner.chapterTitle ? `${remoteBanner.chapterTitle} · ` : ''}
              {Math.round(remoteBanner.percentage * 100)}%
            </span>
            <button
              type="button"
              onClick={() => {
                setUndoPosition(readingPosition.current ?? latestLocationRef.current);
                void restorePosition(remoteBanner);
              }}
              className="shrink-0 rounded-full px-3 py-1 font-medium text-[12px]"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              跳转
            </button>
            <button
              type="button"
              className="shrink-0 text-[12px]"
              aria-label="保留当前位置"
              onClick={() => {
                pendingRemote.current = false;
                lastSavedCfiRef.current = '';
                readingPosition.current ??= latestLocationRef.current;
                setRemoteBanner(null);
                flushProgress();
              }}
            >
              留在这里
            </button>
          </div>
        )}

        {undoPosition && !remoteBanner && !hasConflict && (
          <div
            className="absolute inset-x-2 top-2 z-30 mx-auto flex w-fit max-w-[calc(100%-1rem)] items-center gap-2 rounded-full border px-3.5 py-1.5 text-[12.5px] shadow-sm"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <span>已同步跳转到远端位置</span>
            <button
              type="button"
              onClick={() => {
                void restorePosition(undoPosition, true);
                setUndoPosition(null);
              }}
              className="flex items-center gap-1 font-medium"
              style={{ color: 'var(--anx-primary)' }}
            >
              <Undo2 size={13} />
              回到原位置
            </button>
            <button aria-label="关闭进度提示" type="button" onClick={() => setUndoPosition(null)}>
              <X size={13} />
            </button>
          </div>
        )}


          {!pageReady && !frameError && (
            <div className="pointer-events-none absolute inset-0 z-10 flex items-center justify-center text-[14px] opacity-65">
              正在排版打开书籍…
            </div>
          )}
          {!pageReady && frameError && (
            <div className="absolute inset-0 z-10 flex flex-col items-center justify-center gap-3 p-6 text-center">
              <div className="font-semibold text-[16px]">无法渲染此书籍</div>
              <div className="text-[13px] opacity-75">{frameError}</div>
              <button
                type="button"
                onClick={exit.leave}
                className="rounded-xl px-4 py-2 text-[14px]"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                {exit.label}
              </button>
            </div>
          )}
          {initialFrameUrl && (
            <iframe
              ref={iframeRef}
              key={reload}
              src={initialFrameUrl}
              title={book?.title ?? 'Anx Reader'}
              className="h-full w-full border-0"
            />
          )}

          {pageReady && !footnote && <ReadingInfoBars info={styleCfg.readingInfo} location={location} title={book.title} />}
          {!chromeVisible && !tapMap(styleCfg).includes(3) && (
            <button type="button" className="absolute right-2 top-1 rounded bg-[var(--anx-surface)] p-2 text-xs" onClick={() => setToolbar('open')}>显示工具栏</button>
          )}
          {selection && (
            <EpubSelectionMenu
              key={JSON.stringify([selection.cfi, selection.text, selection.footnote])}
              original={selection}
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
                setAiQuote({ text, cfi });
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
                stagePassage(notePassage(book, { cfi, content: text, chapter: location?.chapterTitle ?? '' }));
                setNotice('已暂存选文，可在想法中添加出处。刷新页面后清空。');
                closeSelection();
              }}
            />
          )}
        </div>

        {/* Bottom Progress & Page Turn Bar */}
        {chromeVisible && (
          <footer
            onClickCapture={selection ? closeSelection : undefined}
            className="z-20 flex h-14 items-center gap-3 border-t px-4"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <button
              type="button"
              onClick={() => void bridgeRef.current?.prevPage()}
              className="flex h-9 w-9 items-center justify-center rounded-full hover:opacity-75"
              title="上一页 (←)"
            >
              <ChevronLeft size={20} />
            </button>
            <EpubProgressSlider location={location} initial={book.readingPercentage ?? 0} seek={seek} />
            <button
              type="button"
              onClick={() => void bridgeRef.current?.nextPage()}
              className="flex h-9 w-9 items-center justify-center rounded-full hover:opacity-75"
              title="下一页 (→)"
            >
              <ChevronRight size={20} />
            </button>
          </footer>
        )}
      </div>

      {choosingReference && (
        <ReferencePicker
          current={book}
          onClose={() => setChoosingReference(false)}
          onPick={(selected) => {
            setChoosingReference(false);
            setSidePanel('none');
            setShowTranslateMenu(false);
            setSource(undefined);
            setReference(selected);
          }}
        />
      )}
      {reference && (
        <ReferencePane
          inert={overlay.active}
          key={JSON.stringify([reference.bookKey, reference.filePath, reference.fileSha256, reload, source?.revision])}
          passage={source?.passage}
          onOpenReference={openNoteReference}
          book={reference}
          fallback={
            reference.bookKey === bookKey
              ? location?.cfi || book.lastReadPosition
              : reference.lastReadPosition
          }
          cfg={styleCfg}
          fontUrl={fontUrl}
          rules={rules}
          backRef={referenceBack}
          onBack={closeLayer}
          onChange={() => setChoosingReference(true)}
          onClose={() => setReference(undefined)}
          onContinue={(current, cfi) => {
            setReference(undefined);
            setSidePanel('none');
            if (current.bookKey === bookKey) {
              requestAnimationFrame(() => void bridgeRef.current?.goToCfi(cfi));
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
          className={sidePanel === 'ai' ? chatPanel.className : `absolute inset-y-0 right-0 z-30 flex h-full w-full max-w-[360px] shrink-0 flex-col border-l shadow-xl ${reference ? '' : 'min-[840px]:static min-[840px]:w-[340px]'}`}
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
            color: 'var(--anx-on-surface)',
            ...(sidePanel === 'ai' && !overlay.sheet ? chatPanel.style : {}),
          }}
        >
          {sidePanel === 'thought' && thoughtAnchor && (
            <ThoughtThreadPanel
              key={JSON.stringify([bookKey, thoughtAnchor.cfi, thoughtAnchor.replyTo])}
              bookKey={bookKey}
              version={draftVersion(book)}
              initialReplyTo={thoughtAnchor.replyTo}
              anchorCfi={thoughtAnchor.cfi}
              anchorQuote={thoughtAnchor.quote}
              chapterTitle={thoughtAnchor.chapter}
              notes={notes}
              onClose={() => setSidePanel('none')}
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
              resolveChapter={async href => bridgeRef.current?.call<string>('resolveTocLocation', href)}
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
                void bridgeRef.current?.goToCfi(cfi);
              }}
            />
          )}

          {sidePanel === 'notes' && (
            <BookNotesPanel
              scrollRef={noteScroll}
              notes={notes.filter((n) => !n.isDeleted && n.type !== 'bookmark')}
              onClose={() => setSidePanel('none')}
              onSelectNote={(n) => {
                if (!isIndependentNote(n.cfi))
                  void bridgeRef.current?.call('showBookPassage', n.cfi, n.content).catch(() => {});
                setThoughtAnchor({
                  cfi: n.cfi,
                  quote: n.content,
                  chapter: n.chapter,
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
              <form onSubmit={handleRunSearch} className="flex gap-2 p-3">
                <input
                  value={searchQuery}
                  onChange={(e) => setSearchQuery(e.target.value)}
                  placeholder="输入原文关键词…"
                  autoFocus
                  className="h-10 flex-1 rounded-xl border px-3 text-[14px] outline-none"
                  style={{
                    borderColor: 'var(--anx-outline-variant)',
                    backgroundColor: 'var(--anx-surface)',
                  }}
                />
                <button
                  type="submit"
                  className="rounded-xl px-4 text-[13.5px] font-medium"
                  style={{
                    backgroundColor: 'var(--anx-primary)',
                    color: 'var(--anx-on-primary)',
                  }}
                >
                  搜索
                </button>
              </form>
              {searchProgress < 1 && (
                <div className="px-4 text-[12px] opacity-70">
                  检索进度 {Math.round(searchProgress * 100)}%…
                </div>
              )}
              <div className="flex-1 space-y-2 overflow-y-auto px-3 pb-4">
                {searchResults.map((group, gi) => (
                  <div key={gi}>
                    {group.label && (
                      <div
                        className="mb-1 px-1 font-semibold text-[12px]"
                        style={{ color: 'var(--anx-primary)' }}
                      >
                        {group.label}
                      </div>
                    )}
                    {group.subitems?.map((item, si) => (
                      <button
                        key={si}
                        type="button"
                        onClick={() => {
                          if (reference || window.innerWidth < 840) setSidePanel('none');
                          void bridgeRef.current?.goToCfi(item.cfi);
                        }}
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
                    ))}
                  </div>
                ))}
              </div>
            </div>
          )}

          {sidePanel === 'style' && <StyleControls style={style} onClose={() => setSidePanel('none')} />}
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
                  if (next) localStorage.setItem(outlineKey, JSON.stringify(next));
                  else localStorage.removeItem(outlineKey);
                  setOutline(next);
                  setSidePanel('toc');
                }}
                onRefresh={() => {
                  setPageReady(false);
                  setReadingFocus(false);
                  setShowTtsBar(false);
                  setReload((v) => v + 1);
                }}
              />
            </div>
          )}

          {sidePanel === 'ai' && book && (
            <InBookAiPanel
              capturePage={() => captureReadingPage(iframeRef.current)}
              format={book.format}
              fileSha256={book.fileSha256}
              key={bookKey}
              bookKey={bookKey}
              bookTitle={book.title}
              chapterTitle={location?.chapterTitle ?? ''}
              currentCfi={location?.cfi ?? book.lastReadPosition ?? ''}
              initialQuote={aiQuote?.text}
              initialQuoteCfi={aiQuote?.cfi}
              getChapterText={async () => {
                try {
                  return (await bridgeRef.current?.theChapterContent({ maxChars: 6000 })) ?? '';
                } catch {
                  return '';
                }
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
          closing={!showTtsBar}
          backRef={ttsBack}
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
            <a target="_blank" rel="noreferrer" href={externalLink}>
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
  const renderItem = ({ item, path }: (typeof all)[number], i: number) => {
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
        {children && (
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
          <button onClick={() => onRules('chapters')}>调整目录</button>
          <button onClick={() => onRules('replacements')}>正文替换</button>
        </div>
      )}
      {tab === 'toc' ? (
        rows.length ? (
          <div className="flex min-h-0 flex-1 flex-col p-2">
            <ChapterList items={rows} current={current} render={renderItem} />
          </div>
        ) : (
          <div className="p-6 text-center text-[13px] opacity-60">暂无目录</div>
        )
      ) : (
        <div className="flex-1 overflow-y-auto overscroll-contain p-2">
          {bookmarks.length > 0 ? (
            bookmarks.map((bm) => (
              <button
                key={bm.noteKey}
                type="button"
                onClick={() => onJumpCfi(bm.cfi)}
                className="mb-2 w-full rounded-xl border p-3 text-left text-[13px]"
                style={{
                  borderColor: 'var(--anx-outline-variant)',
                  backgroundColor: 'var(--anx-surface)',
                }}
              >
                <div className="flex justify-between gap-2 font-medium">
                  <span className="truncate">{bm.chapter || '书签'}</span>
                  <span className="shrink-0 tabular-nums">{bookmarkLabel(bm.color)}</span>
                </div>
                <div className="mt-1 line-clamp-2 opacity-75">{bm.content}</div>
              </button>
            ))
          ) : (
            <div className="p-6 text-center text-[13px] opacity-60">暂无书签</div>
          )}
        </div>
      )}
    </div>
  );
}

function BookNotesPanel({
  scrollRef,
  notes,
  onClose,
  onSelectNote,
}: {
  notes: CloudNote[];
  onClose: () => void;
  scrollRef: React.Ref<HTMLDivElement>;
  onSelectNote: (n: CloudNote) => void;
}) {
  const prefs = useSharedPreferences('notes');
  const conflict = prefs.conflicts.includes('showThoughtCounts');
  return (
    <div className="flex h-full flex-col">
      <div
        className="flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="flex items-center gap-2">
          <Highlighter size={18} style={{ color: 'var(--anx-primary)' }} />
          <span className="font-semibold text-[16px]">本书笔记 ({notes.length})</span>
        </div>
        <button type="button" aria-label="关闭本书笔记" onClick={onClose}>
          <X size={18} />
        </button>
      </div>
      <label className="flex items-center justify-between gap-2 px-4 py-2 text-sm">
        显示想法数
        <input
          type="checkbox"
          checked={prefs.values.showThoughtCounts !== false}
          disabled={!prefs.ready || prefs.saving || conflict}
          onChange={(e) => void prefs.save({ showThoughtCounts: e.target.checked }).catch(() => {})}
        />
      </label>
      {(conflict || prefs.failed) && (
        <p className="px-4 text-sm" role="alert">
          {conflict ? '想法数偏好有不同版本，请在原生端核对。' : '想法数偏好暂不可用，请检查网络。'}
        </p>
      )}
      <div ref={scrollRef} className="flex-1 space-y-2.5 overflow-y-auto overscroll-contain p-3">
        {notes.length === 0 ? (
          <div className="p-6 text-center text-[13px] opacity-60">选中正文即可划线或记录想法。</div>
        ) : (
          notes.map((n) => (
            <button
              key={n.noteKey}
              type="button"
              onClick={() => onSelectNote(n)}
              className="w-full rounded-xl border p-3 text-left transition-opacity hover:opacity-90"
              style={{
                borderColor: n.hasConflict ? '#d97706' : 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            >
              <div
                className="border-l-3 pl-2 text-[13px] leading-relaxed"
                style={{ borderLeftColor: `#${n.color.replace(/^#/, '') || '66CCFF'}` }}
              >
                <div className="line-clamp-3">{n.content}</div>
              </div>
              {n.readerNote && (
                <div className="mt-2 line-clamp-3 text-[13.5px] font-medium">{n.readerNote}</div>
              )}
              <div
                className="mt-1.5 flex items-center justify-between text-[11px]"
                style={{ color: 'var(--anx-on-surface-variant)' }}
              >
                <span className="truncate">{n.chapter}</span>
                {n.hasConflict && <span className="font-semibold text-amber-600">存在冲突</span>}
              </div>
            </button>
          ))
        )}
      </div>
    </div>
  );
}
