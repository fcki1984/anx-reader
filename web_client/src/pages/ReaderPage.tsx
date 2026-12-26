import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  Bookmark,
  BookmarkCheck,
  BookMarked,
  ChevronLeft,
  ChevronRight,
  Copy,
  Focus,
  Highlighter,
  Languages,
  List,
  MessageSquare,
  Search,
  Share2,
  SlidersHorizontal,
  Sparkles,
  Undo2,
  Volume2,
  X,
} from 'lucide-react';
import { useNavigate, useParams, useSearchParams } from 'react-router-dom';
import { api, bookFileUrl } from '../api/client';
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
import { InBookAiPanel } from '../reader/InBookAiPanel';
import { PdfReaderView } from '../reader/PdfReaderView';
import {
  buildReaderFrameUrl,
  HIGHLIGHT_COLORS,
  loadReaderStyle,
  PAPER_PRESETS,
  saveReaderStyle,
  toFoliateStylePayload,
  type PageTurnStyle,
  type ReaderStyleConfig,
} from '../reader/readerStyle';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { TtsControlBar } from '../reader/TtsControlBar';
import { useAnxTheme } from '../theme/ThemeContext';

type SidePanel = 'none' | 'toc' | 'notes' | 'search' | 'style' | 'thought' | 'ai';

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
  const navigate = useNavigate();

  const bookQuery = useQuery({
    queryKey: ['book', bookKey],
    queryFn: () => api.getBook(bookKey),
    enabled: Boolean(bookKey),
  });

  if (bookQuery.isLoading) {
    return (
      <div className="anx-surface flex h-screen items-center justify-center text-[14px] opacity-70">
        正在加载书籍信息…
      </div>
    );
  }

  const book = bookQuery.data;
  if (!book) {
    return (
      <div className="anx-surface flex h-screen flex-col items-center justify-center gap-3">
        <div className="font-semibold text-[16px]">未找到该书籍</div>
        <button
          type="button"
          onClick={() => navigate('/')}
          className="rounded-xl px-4 py-2 text-[13.5px] font-medium"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          返回书架
        </button>
      </div>
    );
  }

  const fmt = book.format.toLowerCase();
  if (fmt === 'pdf') {
    return (
      <PdfReaderView
        book={book}
        initialCfiParam={initialCfiParam}
        latestRemoteEvent={latestRemoteEvent}
      />
    );
  }
  if (fmt === 'cbz') {
    return (
      <ComicReaderView
        book={book}
        initialCfiParam={initialCfiParam}
        latestRemoteEvent={latestRemoteEvent}
      />
    );
  }
  return (
    <EpubReaderView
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
  const queryClient = useQueryClient();
  const { tokens, prefs } = useAnxTheme();

  const iframeRef = useRef<HTMLIFrameElement>(null);
  const bridgeRef = useRef<FoliateBridge | null>(null);
  const frameTokenRef = useRef(
    typeof crypto !== 'undefined' && crypto.randomUUID
      ? crypto.randomUUID()
      : `${Date.now()}-${Math.random()}`,
  );

  const [styleCfg, setStyleCfg] = useState<ReaderStyleConfig>(loadReaderStyle);
  const [chromeVisible, setChromeVisible] = useState(true);
  const [sidePanel, setSidePanel] = useState<SidePanel>('none');
  const [toc, setToc] = useState<TocItem[]>([]);
  const [location, setLocation] = useState<RelocatedPayload | null>(null);
  const [pageReady, setPageReady] = useState(false);
  const [frameError, setFrameError] = useState<string | null>(null);
  const [selection, setSelection] = useState<SelectionPayload | null>(null);
  const [thoughtAnchor, setThoughtAnchor] = useState<{
    cfi: string;
    quote: string;
    chapter: string;
  } | null>(null);
  const [shareQuote, setShareQuote] = useState<string | null>(null);
  const [zoomImage, setZoomImage] = useState<string | null>(null);
  const [readingFocus, setReadingFocus] = useState(false);

  // Search state
  const [searchQuery, setSearchQuery] = useState('');
  const [searchResults, setSearchResults] = useState<SearchResultPayload[]>([]);
  const [searchProgress, setSearchProgress] = useState<number>(1);

  // M4 Bilingual translation, TTS, Glossary & In-Book AI state
  const [translationMode, setTranslationMode] = useState<FoliateTranslationMode>('off');
  const [showTranslateMenu, setShowTranslateMenu] = useState(false);
  const [showGlossary, setShowGlossary] = useState(false);
  const [showTtsBar, setShowTtsBar] = useState(false);
  const [aiQuote, setAiQuote] = useState<{ text: string; cfi: string } | null>(null);
  const [inlineTranslation, setInlineTranslation] = useState<{
    source: string;
    result: string;
    loading: boolean;
    error?: string;
  } | null>(null);

  // Real-time remote progress banner & undo stack
  const [remoteBanner, setRemoteBanner] = useState<RemoteProgressBanner | null>(null);
  const [undoCfi, setUndoCfi] = useState<string | null>(null);

  const notesQuery = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
    enabled: Boolean(bookKey),
  });

  const fontsQuery = useQuery({
    queryKey: ['assets', 'font'],
    queryFn: () => api.listAssets('font'),
  });

  const replacementsQuery = useQuery({
    queryKey: ['readingData', 'replacements'],
    queryFn: () =>
      api.listReadingData<{
        pattern?: string;
        replacement?: string;
        isRegex?: boolean;
        enabled?: boolean;
      }>('replacements'),
  });
  const replacementsRef = useRef(replacementsQuery.data?.items ?? []);
  replacementsRef.current = replacementsQuery.data?.items ?? [];

  const notes = notesQuery.data?.notes ?? [];
  const latestLocationRef = useRef<RelocatedPayload | null>(null);
  const lastSavedCfiRef = useRef<string>('');
  const progressTimerRef = useRef<number | null>(null);

  // Active reading time accumulator (pauses when hidden or idle > 3 min)
  const pendingSecondsRef = useRef(0);
  const lastActivityRef = useRef(Date.now());

  const flushReadingTime = useCallback(
    (keepalive = false) => {
      const delta = pendingSecondsRef.current;
      if (!bookKey || delta <= 0) return;
      pendingSecondsRef.current = 0;
      const today = new Date().toISOString().slice(0, 10);
      const idempotencyKey = `web-rt-${bookKey}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
      void api
        .addReadingTime(bookKey, { deltaSeconds: delta, date: today, idempotencyKey }, { keepalive })
        .catch(() => {
          pendingSecondsRef.current += delta;
        });
    },
    [bookKey],
  );

  const flushProgress = useCallback(
    (loc: RelocatedPayload | null, keepalive = false) => {
      if (!bookKey || !loc?.cfi || loc.cfi === lastSavedCfiRef.current) return;
      lastSavedCfiRef.current = loc.cfi;
      void api
        .updateProgress(
          bookKey,
          {
            lastReadPosition: loc.cfi,
            readingPercentage: Number.isFinite(loc.percentage) ? loc.percentage : 0,
            chapterTitle: loc.chapterTitle,
          },
          { keepalive },
        )
        .catch(() => {
          lastSavedCfiRef.current = '';
        });
    },
    [bookKey],
  );

  // Tick active reading seconds every 1s; flush every 30s and on pagehide/visibilitychange
  useEffect(() => {
    const touch = () => {
      lastActivityRef.current = Date.now();
    };
    window.addEventListener('pointerdown', touch);
    window.addEventListener('keydown', touch);

    const tickTimer = window.setInterval(() => {
      if (document.visibilityState !== 'visible') return;
      if (Date.now() - lastActivityRef.current > 180_000) return;
      pendingSecondsRef.current += 1;
      if (pendingSecondsRef.current >= 30) {
        flushReadingTime(false);
      }
    }, 1000);

    const onVisibility = () => {
      if (document.visibilityState === 'hidden') {
        flushProgress(latestLocationRef.current, true);
        flushReadingTime(true);
      }
    };
    const onPageHide = () => {
      flushProgress(latestLocationRef.current, true);
      flushReadingTime(true);
    };

    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('pagehide', onPageHide);
    return () => {
      window.clearInterval(tickTimer);
      window.removeEventListener('pointerdown', touch);
      window.removeEventListener('keydown', touch);
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('pagehide', onPageHide);
      if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
      flushProgress(latestLocationRef.current, true);
      flushReadingTime(true);
    };
  }, [flushProgress, flushReadingTime]);

  // Listen to SSE remote events for this book -> live progress jump notice
  useEffect(() => {
    if (!latestRemoteEvent || !bookKey) return;
    for (const ch of latestRemoteEvent.changes) {
      if (
        ch.type === 'book.progress' &&
        ch.bookKey === bookKey &&
        ch.lastReadPosition &&
        ch.lastReadPosition !== latestLocationRef.current?.cfi
      ) {
        setRemoteBanner({
          sourceName: latestRemoteEvent.sourceName || '其他设备',
          cfi: ch.lastReadPosition,
          percentage: ch.readingPercentage ?? 0,
          chapterTitle: ch.chapterTitle,
        });
      }
    }
  }, [latestRemoteEvent, bookKey]);

  const toFoliateAnnotations = useCallback(
    (items: CloudNote[]) =>
      items
        .filter((n) => !n.isDeleted && n.cfi)
        .map((n) => ({
          id: n.noteKey,
          value: n.cfi,
          type: n.type,
          color: `#${n.color.replace(/^#/, '') || '66CCFF'}`,
          note: n.readerNote ?? '',
        })),
    [],
  );

  // Sync rendered annotations whenever notes change and reader is ready
  const notesRef = useRef<CloudNote[]>(notes);
  notesRef.current = notes;
  useEffect(() => {
    if (!pageReady || !bridgeRef.current) return;
    void bridgeRef.current.renderAnnotations(toFoliateAnnotations(notes)).catch(() => {});
  }, [notes, pageReady, toFoliateAnnotations]);

  // Keep foliate style synchronized without reloading iframe
  useEffect(() => {
    saveReaderStyle(styleCfg);
    if (!pageReady || !bridgeRef.current) return;
    const payload = toFoliateStylePayload(styleCfg, {
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion: prefs.reduceMotion || prefs.eInk,
    });
    void bridgeRef.current.changeStyle(payload).catch(() => {});
  }, [styleCfg, tokens.paper, tokens.ink, prefs.reduceMotion, prefs.eInk, pageReady]);

  // Compute initial reader-frame URL ONCE when book first loads (subsequent style changes use changeStyle)
  const initialFrameUrl = useMemo(() => {
    if (!book || !book.hasFile) return null;
    const initialStyle = toFoliateStylePayload(styleCfg, {
      paper: tokens.paper,
      ink: tokens.ink,
      reduceMotion: prefs.reduceMotion || prefs.eInk,
    });
    return buildReaderFrameUrl({
      bookUrl: bookFileUrl(book),
      initialCfi: initialCfiParam || book.lastReadPosition || '',
      frameToken: frameTokenRef.current,
      stylePayload: initialStyle,
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [book?.bookKey, book?.fileSha256, initialCfiParam]);

  // Mount FoliateBridge
  useEffect(() => {
    if (!initialFrameUrl) return;
    const bridge = new FoliateBridge(
      () => iframeRef.current?.contentWindow ?? null,
      frameTokenRef.current,
      {
        onLoadEnd: () => {
          setPageReady(true);
          setFrameError(null);
        },
        onSetToc: (items) => setToc(items),
        onRelocated: (loc) => {
          lastActivityRef.current = Date.now();
          latestLocationRef.current = loc;
          setLocation(loc);
          if (progressTimerRef.current) window.clearTimeout(progressTimerRef.current);
          progressTimerRef.current = window.setTimeout(() => {
            flushProgress(loc, false);
          }, 1500);
        },
        onRenderAnnotations: () => {
          void bridge.renderAnnotations(toFoliateAnnotations(notesRef.current)).catch(() => {});
        },
        onAnnotationClick: (ann) => {
          const matched = notesRef.current.find(
            (n) => n.noteKey === ann.id || n.cfi === (ann.value ?? ann.cfi),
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
          if (sel.text?.trim()) setSelection(sel);
        },
        onSelectionCleared: () => setSelection(null),
        onClick: ({ x }) => {
          setSelection(null);
          if (x < 0.25) {
            void bridge.prevPage();
          } else if (x > 0.75) {
            void bridge.nextPage();
          } else {
            setChromeVisible((v) => !v);
          }
        },
        onImageClick: (base64) => setZoomImage(base64),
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
            const existing = notesRef.current.find(
              (n) => n.type === 'bookmark' && n.cfi === detail.cfi,
            );
            if (existing) await api.deleteNote(existing.noteKey);
          } else {
            await api.createNote(bookKey, {
              type: 'bookmark',
              cfi: detail.cfi,
              content: detail.content || '书签',
              chapter: latestLocationRef.current?.chapterTitle ?? '',
              color: '66CCFF',
            });
          }
          void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
        },
        onKeyDown: ({ key }) => {
          if (key === 'ArrowRight' || key === ' ') void bridge.nextPage();
          else if (key === 'ArrowLeft') void bridge.prevPage();
          else if (key === 'Escape') {
            setSelection(null);
            setSidePanel('none');
          }
        },
        onFrameError: ({ message }) => setFrameError(message),
        onTranslateParallel: async (texts) => {
          if (!texts.length) return [];
          try {
            const res = await api.translateTexts({ texts, bookKey });
            return res.translations;
          } catch {
            return texts.map(() => null);
          }
        },
        onTranslateText: async (text, sentences) => {
          try {
            if (sentences && sentences.length > 0) {
              const res = await api.translateTexts({ texts: sentences, bookKey });
              return res.translations;
            }
            const res = await api.translateTexts({ texts: [text], bookKey });
            return res.translation;
          } catch {
            return null;
          }
        },
        onParallelMenu: () => setShowTranslateMenu((v) => !v),
        onParallelReturnTap: () => {
          setTranslationMode('off');
          void bridge.setTranslationMode('off').catch(() => {});
        },
        onReplaceChapterText: (input) => {
          const rules = replacementsRef.current.filter((r) => r.data.enabled !== false && r.data.pattern);
          if (!rules.length) return input;
          const applyOne = (s: string): string => {
            let cur = s;
            for (const r of rules) {
              const pat = r.data.pattern ?? '';
              const rep = r.data.replacement ?? '';
              if (!pat) continue;
              try {
                cur = r.data.isRegex ? cur.replace(new RegExp(pat, 'g'), rep) : cur.split(pat).join(rep);
              } catch {
                // ignore invalid regex
              }
            }
            return cur;
          };
          if (typeof input === 'string') return applyOne(input);
          if (Array.isArray(input)) return input.map((v) => (typeof v === 'string' ? applyOne(v) : v));
          return input;
        },
      },
    );
    bridgeRef.current = bridge;
    return () => {
      bridge.dispose();
      bridgeRef.current = null;
    };
  }, [initialFrameUrl, bookKey, flushProgress, queryClient, toFoliateAnnotations]);

  const applyTranslationMode = useCallback(
    async (mode: FoliateTranslationMode, resetCache = false) => {
      setTranslationMode(mode);
      setShowTranslateMenu(false);
      try {
        await bridgeRef.current?.setTranslationMode(mode, resetCache, {
          title: '平行双语对照',
          stacked: window.innerWidth < 800,
          loading: '正在翻译…',
          retry: '翻译失败，点击重试',
          empty: '当前页无待翻译句子',
        });
      } catch {
        // ignore if book not yet ready
      }
    },
    [],
  );

  const handleTranslateSelection = useCallback(async () => {
    if (!selection?.text) return;
    const source = selection.text.trim();
    setInlineTranslation({ source, result: '', loading: true });
    try {
      const res = await api.translateTexts({ texts: [source], bookKey });
      setInlineTranslation({ source, result: res.translation, loading: false });
    } catch (err) {
      setInlineTranslation({
        source,
        result: '',
        loading: false,
        error: String((err as Error).message || err),
      });
    }
  }, [selection, bookKey]);

  // Global desktop keyboard navigation when focus is outside iframe
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const tag = (e.target as HTMLElement | null)?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
      if (e.key === 'ArrowRight' || e.key === ' ') {
        e.preventDefault();
        void bridgeRef.current?.nextPage();
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        void bridgeRef.current?.prevPage();
      } else if (e.key === 'Escape') {
        setSidePanel('none');
        setSelection(null);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  const handleHighlightSelection = async (hexColor: string) => {
    if (!selection || !bookKey) return;
    await api.createNote(bookKey, {
      type: 'highlight',
      cfi: selection.cfi,
      content: selection.text,
      chapter: location?.chapterTitle ?? '',
      color: hexColor,
    });
    setSelection(null);
    void bridgeRef.current?.clearSelection();
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  const handleOpenThoughtForSelection = () => {
    if (!selection) return;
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

  const activePaper = styleCfg.customPaperColor || tokens.paper;
  const activeInk = styleCfg.customInkColor || tokens.ink;
  const pct = Math.round((location?.percentage ?? book?.readingPercentage ?? 0) * 100);
  const conflictCount = notes.filter((n) => !n.isDeleted && n.hasConflict).length;

  return (
    <div
      className="relative flex h-screen w-screen overflow-hidden"
      style={{ backgroundColor: activePaper, color: activeInk }}
    >
      {/* Main Reading Viewport */}
      <div className="relative flex min-w-0 flex-1 flex-col">
        {/* Top Chrome Bar */}
        {chromeVisible && (
          <header
            className="z-20 flex h-14 items-center justify-between border-b px-3 backdrop-blur-md"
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
                  flushProgress(latestLocationRef.current, true);
                  flushReadingTime(true);
                  navigate('/');
                }}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                aria-label="返回书架"
              >
                <ArrowLeft size={20} />
              </button>
              <div className="min-w-0">
                <div className="truncate font-semibold text-[15px]">
                  {book?.title ?? '正在打开…'}
                </div>
                <div
                  className="truncate text-[12px]"
                  style={{ color: 'var(--anx-on-surface-variant)' }}
                >
                  {location?.chapterTitle || book?.author || ''}
                </div>
              </div>
            </div>

            <div className="relative flex items-center gap-1">
              <button
                type="button"
                data-testid="epub-translate-btn"
                onClick={() => setShowTranslateMenu((v) => !v)}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                style={{
                  color: translationMode !== 'off' ? 'var(--anx-primary)' : undefined,
                  backgroundColor:
                    translationMode !== 'off' ? 'var(--anx-primary-container)' : undefined,
                }}
                title="双语翻译与平行对照"
              >
                <Languages size={19} />
              </button>
              {showTranslateMenu && (
                <div
                  className="anx-panel absolute right-24 top-12 z-40 w-52 space-y-1 p-2 text-[12.5px] shadow-xl"
                  style={{ color: 'var(--anx-on-surface)' }}
                >
                  <div className="px-2 py-1 text-[11px] font-semibold opacity-65">翻译对照模式</div>
                  {(
                    [
                      ['off', '关闭翻译'],
                      ['parallel', '平行双语分栏 (Parallel)'],
                      ['bilingual', '逐段双语 (Bilingual)'],
                      ['translation-only', '仅显示译文'],
                      ['sentence', '点句译文 (Sentence)'],
                    ] as Array<[FoliateTranslationMode, string]>
                  ).map(([m, label]) => (
                    <button
                      key={m}
                      type="button"
                      data-testid={`epub-translate-mode-${m}`}
                      onClick={() => void applyTranslationMode(m)}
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
                    </button>
                  ))}
                  <div
                    className="my-1 h-px"
                    style={{ backgroundColor: 'var(--anx-outline-variant)' }}
                  />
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
                onClick={() => setShowTtsBar((v) => !v)}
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
                onClick={() => setSidePanel((p) => (p === 'ai' ? 'none' : 'ai'))}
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
                onClick={() => void bridgeRef.current?.addBookmarkHere()}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                title="添加/移除书签"
              >
                {location?.bookmark?.exists ? (
                  <BookmarkCheck size={20} style={{ color: 'var(--anx-primary)' }} />
                ) : (
                  <Bookmark size={20} />
                )}
              </button>
              <button
                type="button"
                onClick={() => {
                  const next = !readingFocus;
                  setReadingFocus(next);
                  void bridgeRef.current?.setReadingFocus(next);
                }}
                className="flex h-10 w-10 items-center justify-center rounded-full hover:opacity-75"
                style={{
                  color: readingFocus ? 'var(--anx-primary)' : undefined,
                }}
                title="阅读聚焦模式"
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

        {/* Real-time Remote Progress Jump Notice (SSE) */}
        {remoteBanner && (
          <div
            className="z-30 mx-auto mt-2 flex max-w-xl items-center gap-3 rounded-full border px-4 py-2 text-[13px] shadow-md"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-primary)',
              color: 'var(--anx-on-surface)',
            }}
          >
            <span>
              来自 <strong>{remoteBanner.sourceName}</strong> 的更新进度：
              {remoteBanner.chapterTitle ? `${remoteBanner.chapterTitle} · ` : ''}
              {Math.round(remoteBanner.percentage * 100)}%
            </span>
            <button
              type="button"
              onClick={() => {
                if (latestLocationRef.current?.cfi) {
                  setUndoCfi(latestLocationRef.current.cfi);
                }
                void bridgeRef.current?.goToCfi(remoteBanner.cfi);
                setRemoteBanner(null);
              }}
              className="rounded-full px-3 py-1 font-medium text-[12px]"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              跳转
            </button>
            <button type="button" onClick={() => setRemoteBanner(null)}>
              <X size={15} />
            </button>
          </div>
        )}

        {undoCfi && !remoteBanner && (
          <div
            className="z-30 mx-auto mt-2 flex items-center gap-2 rounded-full border px-3.5 py-1.5 text-[12.5px] shadow-sm"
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
                void bridgeRef.current?.goToCfi(undoCfi);
                setUndoCfi(null);
              }}
              className="flex items-center gap-1 font-medium"
              style={{ color: 'var(--anx-primary)' }}
            >
              <Undo2 size={13} />
              回到原位置
            </button>
            <button type="button" onClick={() => setUndoCfi(null)}>
              <X size={13} />
            </button>
          </div>
        )}

        {/* Foliate-js Same-Origin Iframe */}
        <div className="relative flex-1 overflow-hidden">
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
                onClick={() => navigate('/')}
                className="rounded-xl px-4 py-2 text-[14px]"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                返回书架
              </button>
            </div>
          )}
          {initialFrameUrl && (
            <iframe
              ref={iframeRef}
              src={initialFrameUrl}
              title={book?.title ?? 'Anx Reader'}
              className="h-full w-full border-0"
            />
          )}

          {/* Floating Selection Action Menu */}
          {selection && (
            <div
              className="anx-panel absolute z-30 flex flex-wrap items-center gap-1.5 px-2.5 py-2 shadow-xl"
              style={{
                left: `${Math.min(Math.max(selection.left * 100, 8), 65)}%`,
                top: `${Math.min(Math.max(selection.bottom * 100 + 2, 10), 82)}%`,
              }}
            >
              {HIGHLIGHT_COLORS.map((c) => (
                <button
                  key={c.hex}
                  type="button"
                  onClick={() => void handleHighlightSelection(c.hex)}
                  className="h-6 w-6 rounded-full border border-black/15 transition-transform hover:scale-110"
                  style={{ backgroundColor: `#${c.hex}` }}
                  title={`高亮 · ${c.label}`}
                />
              ))}
              <span
                className="mx-1 h-5 w-px"
                style={{ backgroundColor: 'var(--anx-outline-variant)' }}
              />
              <button
                type="button"
                onClick={handleOpenThoughtForSelection}
                className="flex items-center gap-1 rounded-lg px-2 py-1 font-medium text-[12.5px] hover:opacity-80"
                style={{
                  backgroundColor: 'var(--anx-primary-container)',
                  color: 'var(--anx-on-primary-container)',
                }}
              >
                <MessageSquare size={14} />
                写想法
              </button>
              <button
                type="button"
                data-testid="epub-sel-translate-btn"
                onClick={() => void handleTranslateSelection()}
                className="flex items-center gap-1 rounded-lg px-2 py-1 text-[12.5px] hover:opacity-80"
              >
                <Languages size={14} />
                翻译
              </button>
              <button
                type="button"
                data-testid="epub-sel-ai-btn"
                onClick={() => {
                  setAiQuote({ text: selection.text, cfi: selection.cfi });
                  setSidePanel('ai');
                  setSelection(null);
                  void bridgeRef.current?.clearSelection();
                }}
                className="flex items-center gap-1 rounded-lg px-2 py-1 text-[12.5px] hover:opacity-80"
              >
                <Sparkles size={14} style={{ color: 'var(--anx-primary)' }} />
                问 AI
              </button>
              <button
                type="button"
                onClick={async () => {
                  await navigator.clipboard.writeText(selection.text);
                  setSelection(null);
                  void bridgeRef.current?.clearSelection();
                }}
                className="flex items-center gap-1 rounded-lg px-2 py-1 text-[12.5px] hover:opacity-80"
              >
                <Copy size={14} />
                复制
              </button>
              <button
                type="button"
                onClick={() => {
                  setShareQuote(selection.text);
                  setSelection(null);
                  void bridgeRef.current?.clearSelection();
                }}
                className="flex items-center gap-1 rounded-lg px-2 py-1 text-[12.5px] hover:opacity-80"
              >
                <Share2 size={14} />
                摘录卡
              </button>
            </div>
          )}

          {/* Inline Selection Translation Result Card */}
          {inlineTranslation && (
            <div
              data-testid="epub-inline-translation"
              className="anx-panel absolute bottom-4 left-1/2 z-30 w-[90%] max-w-lg -translate-x-1/2 p-4 shadow-xl"
            >
              <div className="mb-1.5 flex items-center justify-between gap-2">
                <span className="flex items-center gap-1.5 font-semibold text-[13px]">
                  <Languages size={14} style={{ color: 'var(--anx-primary)' }} />
                  划词译文
                </span>
                <button
                  type="button"
                  onClick={() => setInlineTranslation(null)}
                  className="opacity-65 hover:opacity-100"
                >
                  <X size={15} />
                </button>
              </div>
              <div className="mb-2 line-clamp-2 text-[12px] opacity-65">
                {inlineTranslation.source}
              </div>
              {inlineTranslation.loading ? (
                <div className="text-[13px] opacity-75">正在通过云端代理翻译…</div>
              ) : inlineTranslation.error ? (
                <div className="text-[12.5px] text-red-500">{inlineTranslation.error}</div>
              ) : (
                <div className="whitespace-pre-wrap text-[13.5px] leading-relaxed">
                  {inlineTranslation.result}
                </div>
              )}
            </div>
          )}
        </div>

        {/* Bottom Progress & Page Turn Bar */}
        {chromeVisible && (
          <footer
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
            <input
              type="range"
              min={0}
              max={1000}
              value={Math.round((location?.percentage ?? book?.readingPercentage ?? 0) * 1000)}
              onChange={(e) => {
                const frac = Number(e.target.value) / 1000;
                void bridgeRef.current?.goToPercent(frac);
              }}
              className="h-1.5 flex-1 cursor-pointer accent-[var(--anx-primary)]"
            />
            <span
              className="w-24 text-right text-[12.5px] tabular-nums"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              {pct}%
              {location?.chapterCurrentPage && location?.chapterTotalPages
                ? ` · ${location.chapterCurrentPage}/${location.chapterTotalPages}`
                : ''}
            </span>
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

      {/* Collapsible Right Side Panel (TOC / Notes / Search / Style / Thought Thread) */}
      {sidePanel !== 'none' && (
        <aside
          className="z-30 flex h-full w-full max-w-[360px] shrink-0 flex-col border-l shadow-xl sm:w-[340px]"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
            color: 'var(--anx-on-surface)',
          }}
        >
          {sidePanel === 'thought' && thoughtAnchor && (
            <ThoughtThreadPanel
              bookKey={bookKey}
              anchorCfi={thoughtAnchor.cfi}
              anchorQuote={thoughtAnchor.quote}
              chapterTitle={thoughtAnchor.chapter}
              notes={notes}
              onClose={() => setSidePanel('none')}
              onJumpToCfi={(cfi) => void bridgeRef.current?.goToCfi(cfi)}
              onCreateThought={async (p) => {
                await api.createNote(bookKey, {
                  type: 'thought',
                  cfi: p.cfi,
                  content: p.content,
                  chapter: p.chapter,
                  color: '66CCFF',
                  readerNote: p.readerNote,
                  replyTo: p.replyTo,
                });
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
              }}
              onUpdateThought={async (noteKey, readerNote) => {
                await api.updateNote(noteKey, { bookKey, readerNote });
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
              }}
              onDeleteThought={async (noteKey) => {
                await api.deleteNote(noteKey);
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
              }}
              onResolveConflict={async (noteKey, text) => {
                await api.resolveNoteConflict(
                  noteKey,
                  text === null ? { delete: true } : { readerNote: text },
                );
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                void queryClient.invalidateQueries({ queryKey: ['books'] });
              }}
            />
          )}

          {sidePanel === 'toc' && (
            <TocPanel
              toc={toc}
              bookmarks={notes.filter((n) => n.type === 'bookmark' && !n.isDeleted)}
              currentHref={location?.chapterHref}
              onClose={() => setSidePanel('none')}
              onJumpHref={(href) => void bridgeRef.current?.goToHref(href)}
              onJumpCfi={(cfi) => void bridgeRef.current?.goToCfi(cfi)}
            />
          )}

          {sidePanel === 'notes' && (
            <BookNotesPanel
              notes={notes.filter((n) => !n.isDeleted && n.type !== 'bookmark')}
              onClose={() => setSidePanel('none')}
              onSelectNote={(n) => {
                void bridgeRef.current?.goToCfi(n.cfi);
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
                        onClick={() => void bridgeRef.current?.goToCfi(item.cfi)}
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

          {sidePanel === 'style' && (
            <ReaderStylePanel
              styleCfg={styleCfg}
              fonts={fontsQuery.data?.items ?? []}
              onChange={(patch) => setStyleCfg((prev) => ({ ...prev, ...patch }))}
              onClose={() => setSidePanel('none')}
            />
          )}

          {sidePanel === 'ai' && book && (
            <InBookAiPanel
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
                if (locator.startsWith('epubcfi(')) {
                  void bridgeRef.current?.goToCfi(locator);
                } else {
                  void bridgeRef.current?.goToHref(locator);
                }
              }}
              onSaveAsThought={async (p) => {
                await api.createNote(bookKey, {
                  type: 'thought',
                  cfi: p.cfi || location?.cfi || '',
                  content: p.content,
                  chapter: location?.chapterTitle ?? '',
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
      {showTtsBar && (
        <TtsControlBar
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
          onUpdated={() => {
            if (translationMode !== 'off') {
              void applyTranslationMode(translationMode, true);
            }
          }}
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

      {/* Fullscreen Image Lightbox */}
      {zoomImage && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-6"
          onClick={() => setZoomImage(null)}
        >
          <img
            src={zoomImage}
            alt="插图预览"
            className="max-h-full max-w-full rounded-xl object-contain"
          />
        </div>
      )}
    </div>
  );
}

function TocPanel({
  toc,
  bookmarks,
  currentHref,
  onClose,
  onJumpHref,
  onJumpCfi,
}: {
  toc: TocItem[];
  bookmarks: CloudNote[];
  currentHref?: string;
  onClose: () => void;
  onJumpHref: (href: string) => void;
  onJumpCfi: (cfi: string) => void;
}) {
  const [tab, setTab] = useState<'toc' | 'bookmarks'>('toc');

  const renderTocItems = (items: TocItem[], depth = 0): React.ReactNode =>
    items.map((item, i) => {
      const active =
        currentHref && item.href && currentHref.split('#')[0] === item.href.split('#')[0];
      return (
        <div key={`${item.href}-${i}`}>
          <button
            type="button"
            onClick={() => onJumpHref(item.href)}
            className="flex w-full items-center justify-between rounded-xl px-3 py-2 text-left text-[13.5px] hover:opacity-85"
            style={{
              paddingLeft: `${12 + depth * 14}px`,
              backgroundColor: active ? 'var(--anx-primary-container)' : 'transparent',
              color: active ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
              fontWeight: active ? 600 : 400,
            }}
          >
            <span className="truncate">{item.label}</span>
            {typeof item.startPercentage === 'number' && (
              <span className="ml-2 shrink-0 text-[11px] opacity-60">
                {Math.round(item.startPercentage * 100)}%
              </span>
            )}
          </button>
          {item.subitems?.length ? renderTocItems(item.subitems, depth + 1) : null}
        </div>
      );
    });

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
              backgroundColor:
                tab === 'toc' ? 'var(--anx-primary-container)' : 'transparent',
            }}
          >
            目录 ({toc.length})
          </button>
          <button
            type="button"
            onClick={() => setTab('bookmarks')}
            className="rounded-lg px-2.5 py-1 font-semibold text-[14px]"
            style={{
              backgroundColor:
                tab === 'bookmarks' ? 'var(--anx-primary-container)' : 'transparent',
            }}
          >
            书签 ({bookmarks.length})
          </button>
        </div>
        <button type="button" onClick={onClose}>
          <X size={18} />
        </button>
      </div>
      <div className="flex-1 overflow-y-auto p-2">
        {tab === 'toc' ? (
          toc.length > 0 ? (
            renderTocItems(toc)
          ) : (
            <div className="p-6 text-center text-[13px] opacity-60">暂无目录</div>
          )
        ) : bookmarks.length > 0 ? (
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
              <div className="font-medium">{bm.chapter || '书签'}</div>
              <div className="mt-1 line-clamp-2 opacity-75">{bm.content}</div>
            </button>
          ))
        ) : (
          <div className="p-6 text-center text-[13px] opacity-60">暂无书签</div>
        )}
      </div>
    </div>
  );
}

function BookNotesPanel({
  notes,
  onClose,
  onSelectNote,
}: {
  notes: CloudNote[];
  onClose: () => void;
  onSelectNote: (n: CloudNote) => void;
}) {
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
        <button type="button" onClick={onClose}>
          <X size={18} />
        </button>
      </div>
      <div className="flex-1 space-y-2.5 overflow-y-auto p-3">
        {notes.length === 0 ? (
          <div className="p-6 text-center text-[13px] opacity-60">
            选中正文即可划线或记录想法。
          </div>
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
                <div className="mt-2 line-clamp-3 text-[13.5px] font-medium">
                  {n.readerNote}
                </div>
              )}
              <div
                className="mt-1.5 flex items-center justify-between text-[11px]"
                style={{ color: 'var(--anx-on-surface-variant)' }}
              >
                <span className="truncate">{n.chapter}</span>
                {n.hasConflict && (
                  <span className="font-semibold text-amber-600">存在冲突</span>
                )}
              </div>
            </button>
          ))
        )}
      </div>
    </div>
  );
}

function ReaderStylePanel({
  styleCfg,
  fonts,
  onChange,
  onClose,
}: {
  styleCfg: ReaderStyleConfig;
  fonts: Array<{ name: string; url: string }>;
  onChange: (patch: Partial<ReaderStyleConfig>) => void;
  onClose: () => void;
}) {
  return (
    <div className="flex h-full flex-col">
      <div
        className="flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <span className="font-semibold text-[16px]">排版与阅读主题</span>
        <button type="button" onClick={onClose}>
          <X size={18} />
        </button>
      </div>
      <div className="flex-1 space-y-5 overflow-y-auto p-4 text-[13.5px]">
        {/* Paper color presets */}
        <div>
          <div className="mb-2 font-medium">阅读纸色</div>
          <div className="grid grid-cols-3 gap-2">
            {PAPER_PRESETS.map((p) => {
              const active =
                (!styleCfg.customPaperColor && p.id === 'theme') ||
                styleCfg.customPaperColor === p.bg;
              return (
                <button
                  key={p.id}
                  type="button"
                  onClick={() =>
                    onChange({
                      customPaperColor: p.bg || null,
                      customInkColor: p.fg || null,
                    })
                  }
                  className="rounded-xl border px-2 py-2 text-[12.5px] font-medium"
                  style={{
                    backgroundColor: p.bg || 'var(--anx-paper)',
                    color: p.fg || 'var(--anx-ink)',
                    borderColor: active
                      ? 'var(--anx-primary)'
                      : 'var(--anx-outline-variant)',
                    borderWidth: active ? 2 : 1,
                  }}
                >
                  {p.label}
                </button>
              );
            })}
          </div>
        </div>

        {/* Page turn mode */}
        <div>
          <div className="mb-2 font-medium">翻页方式</div>
          <div className="grid grid-cols-2 gap-2">
            {(
              [
                ['slide', '左右平移'],
                ['scroll', '上下滚动'],
                ['noAnimation', '无动画'],
                ['curl', '仿真翻页'],
              ] as Array<[PageTurnStyle, string]>
            ).map(([mode, label]) => (
              <button
                key={mode}
                type="button"
                onClick={() => onChange({ pageTurnStyle: mode })}
                className="rounded-xl border px-3 py-2 text-[13px]"
                style={{
                  backgroundColor:
                    styleCfg.pageTurnStyle === mode
                      ? 'var(--anx-primary-container)'
                      : 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              >
                {label}
              </button>
            ))}
          </div>
        </div>

        {/* Typography sliders */}
        <SliderRow
          label="字号"
          valueLabel={`${Math.round(styleCfg.fontSize * 100)}%`}
          min={0.8}
          max={2.4}
          step={0.05}
          value={styleCfg.fontSize}
          onChange={(v) => onChange({ fontSize: v })}
        />
        <SliderRow
          label="行距"
          valueLabel={styleCfg.lineHeight.toFixed(2)}
          min={1.1}
          max={2.6}
          step={0.05}
          value={styleCfg.lineHeight}
          onChange={(v) => onChange({ lineHeight: v })}
        />
        <SliderRow
          label="段距"
          valueLabel={`${styleCfg.paragraphSpacing.toFixed(1)}em`}
          min={0}
          max={2.4}
          step={0.1}
          value={styleCfg.paragraphSpacing}
          onChange={(v) => onChange({ paragraphSpacing: v })}
        />
        <SliderRow
          label="左右边距"
          valueLabel={`${styleCfg.sideMargin}%`}
          min={2}
          max={20}
          step={1}
          value={styleCfg.sideMargin}
          onChange={(v) => onChange({ sideMargin: v })}
        />
        <SliderRow
          label="最大分栏数"
          valueLabel={`${styleCfg.maxColumnCount} 栏`}
          min={1}
          max={3}
          step={1}
          value={styleCfg.maxColumnCount}
          onChange={(v) => onChange({ maxColumnCount: v })}
        />

        {/* Custom Fonts */}
        <div>
          <div className="mb-1.5 font-medium">阅读字体</div>
          <select
            value={styleCfg.fontName}
            onChange={(e) => {
              const name = e.target.value;
              const match = fonts.find((f) => f.name === name);
              onChange({ fontName: name, fontPath: match?.url ?? '' });
            }}
            className="h-10 w-full rounded-xl border px-3 text-[13.5px] outline-none"
            style={{
              borderColor: 'var(--anx-outline-variant)',
              backgroundColor: 'var(--anx-surface)',
            }}
          >
            <option value="system">跟随系统字体</option>
            <option value="book">书籍原带字体</option>
            {fonts.map((f) => (
              <option key={f.name} value={f.name}>
                {f.name}
              </option>
            ))}
          </select>
        </div>
      </div>
    </div>
  );
}

function SliderRow({
  label,
  valueLabel,
  min,
  max,
  step,
  value,
  onChange,
}: {
  label: string;
  valueLabel: string;
  min: number;
  max: number;
  step: number;
  value: number;
  onChange: (v: number) => void;
}) {
  return (
    <div>
      <div className="mb-1 flex items-center justify-between">
        <span>{label}</span>
        <span className="tabular-nums text-[12px] opacity-75">{valueLabel}</span>
      </div>
      <input
        type="range"
        min={min}
        max={max}
        step={step}
        value={value}
        onChange={(e) => onChange(Number(e.target.value))}
        className="h-1.5 w-full cursor-pointer accent-[var(--anx-primary)]"
      />
    </div>
  );
}
