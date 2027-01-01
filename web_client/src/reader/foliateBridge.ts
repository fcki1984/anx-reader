import type { BookFileResult } from './bookFile';
import type { PageWheel } from './pageGestures';
export type EpubPointer = {
  x: number; y: number; left: number; right: number; width: number; em: number;
  touch?: boolean; atStart?: boolean; atEnd?: boolean;
};

export interface TocItem {
  label: string;
  href: string;
  id?: string | number;
  level: number;
  startPercentage?: number;
  startPage?: number;
  subitems?: TocItem[];
}

export interface RelocatedPayload {
  seekId?: number;
  chapterTitle?: string;
  chapterHref?: string;
  originalTitle?: string;
  originalHref?: string;
  chapterTotalPages?: number;
  chapterCurrentPage?: number;
  bookTotalPages?: number;
  bookCurrentPage?: number;
  cfi: string;
  percentage: number;
  bookmark?: { exists: boolean; cfi?: string };
  writingMode?: string;
}

export interface SelectionPayload {
  gesture?: number;
  text: string;
  cfi: string;
  left: number;
  top: number;
  right: number;
  bottom: number;
  footnote?: boolean;
  contextText?: string;
}

export type SelectionBounds = Pick<SelectionPayload, 'left' | 'right' | 'top' | 'bottom'>;

export interface SearchResultPayload {
  requestId?: number;
  failed?: boolean;
  process?: number;
  label?: string;
  subitems?: Array<{
    cfi: string;
    excerpt?: { pre?: string; match?: string; post?: string };
  }>;
}

export interface FoliateAnnotationInput {
  id: string;
  value: string;
  type: string;
  color: string;
  note?: string;
}

export type FoliateTranslationMode = 'off' | 'parallel' | 'bilingual' | 'translation-only' | 'sentence';

export interface TtsDetail {
  text?: string;
  cfi?: string;
}

interface LoadEndPayload {
  initialTarget?: { resolved: boolean; cfi?: string } | null;
  fixedLayout?: boolean;
  chapterNavigation?: boolean;
}

export interface FoliateEventHandlers {
  onLoadEnd?: (data: LoadEndPayload) => void;
  onSetToc?: (toc: TocItem[]) => void;
  onBookHistory?: (state: { back: boolean; forward: boolean }) => void;
  onReadingPosition?: (loc: RelocatedPayload) => void;
  onRelocated?: (loc: RelocatedPayload) => void;
  onRenderAnnotations?: () => void;
  onAnnotationClick?: (data: { id?: string; value?: string; cfi?: string; type?: string }, pos?: SelectionBounds) => void;
  onSelectionEnd?: (sel: SelectionPayload) => void;
  onSelectionCleared?: () => void;
  onClick?: (position?: EpubPointer) => void;
  onReaderWheel?: (wheel: PageWheel) => void;
  onReaderPointer?: (position: EpubPointer) => void;
  onBookDirection?: (rtl: boolean) => void;
  onWordSelection?: (selected: boolean) => void;
  onImageClick?: (base64: string) => void;
  onSearch?: (res: SearchResultPayload) => void;
  onBookmark?: (data: {
    remove: boolean;
    detail: { cfi: string; content: string; percentage: number };
  }) => void;
  onKeyDown?: (data: { key: string; code: string }) => void;
  onFootnote?: (open: boolean) => void;
  onReadingFocusClosed?: () => void;
  onExternalLink?: (url: string) => void;
  onOpenBookFile?: () => Promise<BookFileResult>;
  onOpeningStage?: (stage: string) => void;
  onFrameError?: (data: { message: string; code?: string }) => void;
  onReplaceChapterText?: (input: unknown) => Promise<unknown> | unknown;
  onTranslateText?: (text: string, sentences?: string[]) => Promise<unknown> | unknown;
  onTranslateParallel?: (texts: string[]) => Promise<Array<string | null>> | Array<string | null>;
  onParallelMenu?: () => void;
  onParallelReturnTap?: () => void;
}

/**
 * Typed same-origin postMessage bridge between React ReaderPage and
 * `reader-frame.html` (which runs repo `assets/foliate-js/src/book.js`).
 */
export class FoliateBridge {
  private callSeq = 0;
  private readonly pending = new Map<
    number,
    { resolve: (val: unknown) => void; reject: (err: Error) => void }
  >();
  private readonly listener: (ev: MessageEvent) => void;

  constructor(
    private readonly getIframeWindow: () => Window | null,
    private readonly frameToken: string,
    private readonly handlers: FoliateEventHandlers,
  ) {
    this.listener = (ev: MessageEvent) => {
      if (ev.origin !== window.location.origin || (ev.source && ev.source !== this.getIframeWindow())) return;
      const msg = ev.data as Record<string, unknown> | null;
      if (!msg || !msg.__anxFoliate || msg.frameToken !== this.frameToken) return;

      if (msg.type === 'reply') {
        const id = msg.id as number;
        const entry = this.pending.get(id);
        if (!entry) return;
        this.pending.delete(id);
        if (msg.ok) entry.resolve(msg.result);
        else entry.reject(new Error(String(msg.error ?? 'Foliate call failed')));
        return;
      }

      if (msg.type === 'hostCall') {
        const reqId = msg.reqId as number;
        const name = msg.name as string;
        const respond = (result: unknown) => {
          this.getIframeWindow()?.postMessage(
            { __anxFoliate: true, frameToken: this.frameToken, type: 'hostReply', reqId, result },
            window.location.origin,
          );
        };
        if (name === 'openBookFile' && this.handlers.onOpenBookFile) {
          // Blob structured cloning shares immutable bytes. Never serialize
          // book data as JSON or allow the frame to choose an arbitrary URL.
          const target = this.getIframeWindow();
          if (!target || target !== ev.source) return;
          this.handlers.onOpenBookFile()
            .then((result) => { if (this.getIframeWindow() === target) respond(result); })
            .catch(() => respond({ error: '未能读取书籍原件，请重试。' }));
        } else if (name === 'replaceChapterText' && this.handlers.onReplaceChapterText) {
          Promise.resolve(this.handlers.onReplaceChapterText(msg.data))
            .then(respond)
            .catch(() => respond(null));
        } else if (name === 'translateParallel' && this.handlers.onTranslateParallel) {
          const texts = Array.isArray(msg.data) ? msg.data.map(String) : [];
          Promise.resolve(this.handlers.onTranslateParallel(texts))
            .then(respond)
            .catch(() => respond(null));
        } else if (name === 'translateText' && this.handlers.onTranslateText) {
          const raw = msg.data;
          const text = Array.isArray(raw) ? String(raw[0] ?? '') : String(raw ?? '');
          const sentences = Array.isArray(raw) && Array.isArray(raw[1]) ? raw[1].map(String) : undefined;
          Promise.resolve(this.handlers.onTranslateText(text, sentences))
            .then(respond)
            .catch(() => respond(null));
        } else {
          respond(null);
        }
        return;
      }

      if (msg.type === 'event') {
        this.dispatchEvent(msg.name as string, msg.data);
      }
    };
    window.addEventListener('message', this.listener);
  }

  private dispatchEvent(name: string, data: unknown) {
    switch (name) {
      case 'onLoadEnd':
        this.handlers.onLoadEnd?.(data as LoadEndPayload);
        break;
      case 'onSetToc':
        this.handlers.onSetToc?.((data as TocItem[]) ?? []);
        break;
      case 'onBookHistory':
        this.handlers.onBookHistory?.(data as { back: boolean; forward: boolean });
        break;
      case 'onTtsNavigate':
        this.narrationStop?.();
        break;
      case 'onReadingPosition':
        this.handlers.onReadingPosition?.(data as RelocatedPayload);
        break;
      case 'onRelocated':
        this.handlers.onRelocated?.(data as RelocatedPayload);
        break;
      case 'renderAnnotations':
        this.handlers.onRenderAnnotations?.();
        break;
      case 'onThoughtClick':
        if (typeof data === 'string') this.handlers.onAnnotationClick?.({ cfi: data });
        break;
      case 'onAnnotationClick':
        this.handlers.onAnnotationClick?.(
          ((data as { annotation?: unknown })?.annotation ?? data) as {
            id?: string;
            value?: string;
            cfi?: string;
            type?: string;
          },
          (data as { pos?: SelectionBounds })?.pos,
        );
        break;
      case 'onSelectionEnd': {
        const selection = data as SelectionPayload & { pos?: Partial<SelectionPayload> };
        this.handlers.onSelectionEnd?.({ ...selection, ...selection.pos });
        break;
      }
      case 'onFootnoteOpen':
      case 'onFootnoteClose':
        this.handlers.onFootnote?.(name === 'onFootnoteOpen');
        break;
      case 'onReadingFocusClosed':
        this.handlers.onReadingFocusClosed?.();
        break;
      case 'onExternalLink':
        this.handlers.onExternalLink?.((data as { href?: string })?.href ?? '');
        break;
      case 'onSelectionCleared':
        this.handlers.onSelectionCleared?.();
        break;
      case 'onClick':
        this.handlers.onClick?.(data as EpubPointer);
        break;
      case 'onReaderWheel':
        this.handlers.onReaderWheel?.(data as PageWheel);
        break;
      case 'onReaderPointer':
        this.handlers.onReaderPointer?.(data as EpubPointer);
        break;
      case 'onBookDirection':
        this.handlers.onBookDirection?.(!!data);
        break;
      case 'onWordSelection':
        this.handlers.onWordSelection?.(!!data);
        break;
      case 'onImageClick':
        this.handlers.onImageClick?.(String(data ?? ''));
        break;
      case 'onSearch':
        this.handlers.onSearch?.(data as SearchResultPayload);
        break;
      case 'handleBookmark':
        this.handlers.onBookmark?.(
          data as { remove: boolean; detail: { cfi: string; content: string; percentage: number } },
        );
        break;
      case 'onKeyDown':
        this.handlers.onKeyDown?.(data as { key: string; code: string });
        break;
      case 'onOpeningStage':
        this.handlers.onOpeningStage?.(String(data));
        break;
      case 'onFrameError':
        this.handlers.onFrameError?.(data as { message: string; code?: string });
        break;
      case 'parallelMenu':
        this.handlers.onParallelMenu?.();
        break;
      case 'parallelReturnTap':
        this.handlers.onParallelReturnTap?.();
        break;
    }
  }

  call<T = unknown>(method: string, ...args: unknown[]): Promise<T> {
    const win = this.getIframeWindow();
    if (!win) return Promise.reject(new Error('Reader iframe not ready'));
    if (this.narrationStop &&
        ['nextPage', 'prevPage', 'goToCfi', 'goToHref', 'goToPercent', 'back', 'forward', 'prevSection', 'nextSection'].includes(method))
      this.narrationStop();
    const id = ++this.callSeq;
    return new Promise<T>((resolve, reject) => {
      // These calls walk the book or wait for multiple provider requests.
      // Their own cancellation and dispose() settle them on navigation.
      const extended = ['scanEpubOutline', 'search', 'resolveSearchPassage', 'theChapterContent',
        'getChapterContentByHref', '__anxLocalChapter', '__anxSetTranslationMode', 'ttsNext', 'ttsPrev', 'ttsHere',
        'ttsFromCfi', 'ttsNextSection', 'ttsPrevSection'].includes(method);
      const timer = extended ? undefined : setTimeout(
        () => {
          this.pending.delete(id);
          reject(new Error(`Foliate call timeout: ${method}`));
        },
        15000,
      );
      this.pending.set(id, {
        resolve: (v) => {
          clearTimeout(timer);
          resolve(v as T);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      });
      win.postMessage(
        { __anxFoliate: true, frameToken: this.frameToken, type: 'call', id, method, args },
        window.location.origin,
      );
    });
  }

  nextPage = () => this.call('nextPage');
  prevPage = () => this.call('prevPage');
  goToCfi = (cfi: string, pageAnchor = false) => this.call('goToCfi', cfi, pageAnchor);
  goToHref = (href: string) => this.call('goToHref', href);
  goToPercent = (percent: number, seekId?: number) => this.call('goToPercent', percent, seekId);
  changeStyle = (style: Record<string, unknown>) => this.call('changeStyle', style);
  renderAnnotations = (annotations: FoliateAnnotationInput[]) => this.call('renderAnnotations', annotations);
  addAnnotation = (annotation: FoliateAnnotationInput) => this.call('addAnnotation', annotation);
  removeAnnotation = (cfi: string, id?: string, type?: string) =>
    this.call('removeAnnotation', cfi, id, type);
  clearSelection = () => this.call('clearSelection');
  search = (text: string, requestId?: number) => this.call('search', text, { requestId });
  clearSearch = () => this.call('clearSearch');
  addBookmarkHere = () => this.call('addBookmarkHere');
  setReadingFocus = (enabled: boolean) =>
    this.call<boolean>('setReadingFocus', enabled, {
      help: '阅读聚焦',
      previous: '上一个',
      next: '下一个',
      paragraph: '段落',
      sentence: '句子',
      close: '退出聚焦',
    });
  readingFeatures = (rules: Record<string, unknown>, cfi?: string) =>
    this.call('__anxReadingFeatures', rules, cfi);

  // M4 Bilingual / Parallel translation controls (zero-fork foliate-js parallel.js & translator.js)
  setTranslationMode = (
    mode: FoliateTranslationMode,
    resetCache = false,
    options?: {
      title?: string;
      stacked?: boolean;
      loading?: string;
      retry?: string;
      empty?: string;
      menu?: string;
      close?: string;
      returnTap?: string;
      cachedOnly?: boolean;
      uncached?: string;
    },
  ) => this.call('__anxSetTranslationMode', mode, resetCache, options);
  clearTranslations = () => this.call('__anxClearTranslations');
  getTranslationMode = () => this.call<FoliateTranslationMode>('__anxGetTranslationMode');

  // M4 Chapter text extraction for In-Book AI Ask
  theChapterContent = (opts?: { maxChars?: number }) => this.call<string>('theChapterContent', opts ?? {});
  previousContent = (count = 3000) => this.call<string>('previousContent', count);

  // M4 TTS narration & sentence highlighting (zero-fork foliate-js tts.js)
  private narrationStop?: () => void;
  onTtsNavigate = (stop: () => void) => {
    this.narrationStop = stop;
    return () => { if (this.narrationStop === stop) this.narrationStop = undefined; };
  };
  ttsPeekNext = async (signal: AbortSignal) => {
    const [next] = await this.ttsCollectDetails(1, false, 1);
    if (next?.text || signal.aborted) return next?.text ?? '';
    return (await this.call<string>('__anxTtsPreparedNext')) ?? '';
  };
  ttsNextSection = () => this.call<string>('ttsNextSection');
  ttsPrevSection = () => this.call<string>('ttsPrevSection');
  ttsHere = () => this.call<string>('ttsHere');
  ttsFromCfi = (cfi: string) => this.call<string>('ttsFromCfi', cfi);
  ttsNext = (highlight = true) => this.call<string>('ttsNext', highlight);
  ttsPrev = () => this.call<string>('ttsPrev');
  ttsCancelMove = () => { void this.call('ttsCancelMove').catch(() => {}); };
  ttsStop = () => this.call<void>('ttsStop');
  ttsCurrentDetail = () => this.call<TtsDetail | null>('ttsCurrentDetail');
  ttsCollectDetails = (count = 2, includeCurrent = false, offset = 1) =>
    this.call<TtsDetail[]>('ttsCollectDetails', count, includeCurrent, offset);
  ttsHighlightByCfi = (cfi: string, highlight = true) =>
    this.call<string>('ttsHighlightByCfi', cfi, highlight);

  dispose() {
    window.removeEventListener('message', this.listener);
    for (const entry of this.pending.values()) {
      entry.reject(new Error('FoliateBridge disposed'));
    }
    this.pending.clear();
  }
}
