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
  text: string;
  cfi: string;
  left: number;
  top: number;
  right: number;
  bottom: number;
  footnote?: boolean;
}

export interface SearchResultPayload {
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

export interface FoliateEventHandlers {
  onLoadEnd?: (data: { fixedLayout?: boolean; chapterNavigation?: boolean }) => void;
  onSetToc?: (toc: TocItem[]) => void;
  onRelocated?: (loc: RelocatedPayload) => void;
  onRenderAnnotations?: () => void;
  onAnnotationClick?: (data: { id?: string; value?: string; cfi?: string; type?: string }) => void;
  onSelectionEnd?: (sel: SelectionPayload) => void;
  onSelectionCleared?: () => void;
  onClick?: (pos: { x: number; y: number }) => void;
  onImageClick?: (base64: string) => void;
  onSearch?: (res: SearchResultPayload) => void;
  onBookmark?: (data: { remove: boolean; detail: { cfi: string; content: string; percentage: number } }) => void;
  onKeyDown?: (data: { key: string; code: string }) => void;
  onFrameError?: (data: { message: string }) => void;
  onReplaceChapterText?: (input: unknown) => Promise<unknown> | unknown;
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
      if (ev.origin !== window.location.origin) return;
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
        if (name === 'replaceChapterText' && this.handlers.onReplaceChapterText) {
          Promise.resolve(this.handlers.onReplaceChapterText(msg.data))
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
        this.handlers.onLoadEnd?.(data as { fixedLayout?: boolean; chapterNavigation?: boolean });
        break;
      case 'onSetToc':
        this.handlers.onSetToc?.((data as TocItem[]) ?? []);
        break;
      case 'onRelocated':
        this.handlers.onRelocated?.(data as RelocatedPayload);
        break;
      case 'renderAnnotations':
        this.handlers.onRenderAnnotations?.();
        break;
      case 'onAnnotationClick':
        this.handlers.onAnnotationClick?.(
          data as { id?: string; value?: string; cfi?: string; type?: string },
        );
        break;
      case 'onSelectionEnd':
        this.handlers.onSelectionEnd?.(data as SelectionPayload);
        break;
      case 'onSelectionCleared':
        this.handlers.onSelectionCleared?.();
        break;
      case 'onClick':
        this.handlers.onClick?.(data as { x: number; y: number });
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
      case 'onFrameError':
        this.handlers.onFrameError?.(data as { message: string });
        break;
    }
  }

  call<T = unknown>(method: string, ...args: unknown[]): Promise<T> {
    const win = this.getIframeWindow();
    if (!win) return Promise.reject(new Error('Reader iframe not ready'));
    const id = ++this.callSeq;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Foliate call timeout: ${method}`));
      }, 10000);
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
  goToCfi = (cfi: string) => this.call('goToCfi', cfi);
  goToHref = (href: string) => this.call('goToHref', href);
  goToPercent = (percent: number, seekId?: number) =>
    this.call('goToPercent', percent, seekId);
  changeStyle = (style: Record<string, unknown>) => this.call('changeStyle', style);
  renderAnnotations = (annotations: FoliateAnnotationInput[]) =>
    this.call('renderAnnotations', annotations);
  addAnnotation = (annotation: FoliateAnnotationInput) =>
    this.call('addAnnotation', annotation);
  removeAnnotation = (cfi: string, id?: string, type?: string) =>
    this.call('removeAnnotation', cfi, id, type);
  clearSelection = () => this.call('clearSelection');
  search = (text: string) => this.call('search', text, {});
  clearSearch = () => this.call('clearSearch');
  addBookmarkHere = () => this.call('addBookmarkHere');
  setReadingFocus = (enabled: boolean) => this.call('setReadingFocus', enabled, null);

  dispose() {
    window.removeEventListener('message', this.listener);
    for (const entry of this.pending.values()) {
      entry.reject(new Error('FoliateBridge disposed'));
    }
    this.pending.clear();
  }
}
