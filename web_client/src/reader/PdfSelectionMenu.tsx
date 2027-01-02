import { PassageDiscussions } from './PassageDiscussions';
import { useImperativeHandle, useLayoutEffect, useState, type Ref, type RefObject } from 'react';
import {
  ArrowUpToLine,
  BookOpen,
  ChevronLeft,
  Copy,
  Ellipsis,
  Headphones,
  Highlighter,
  Languages,
  MessageCircle,
  NotebookPen,
  Palette,
  Pilcrow,
  Quote,
  Search,
  Share2,
  Text,
  TextCursor,
  Underline,
  Undo2,
  X,
} from 'lucide-react';
import { adjustPdfSelection, type NativePdfRange, type PdfScope } from './pdfSelectionRange';
import { decodePdfRegionAnchor, decodePdfSelectionAnchor } from './locators';
import type { SelectionContext } from './explainText';
import { SelectionResult } from './SelectionResult';
import { useAutomaticSelection } from './useAutomaticSelection';
import { selectionActions, SelectionPalette } from './SelectionActions';
import { SelectionSearch } from './SelectionSearch';
import type { useReadingMarks } from './useReadingMarks';

export interface PdfTextSelectionPopup {
  gesture?: number;
  stillSelected?: () => boolean;
  pageNumber: number;
  text: string;
  cfi: string;
  x: number;
  y: number;
  bottom?: number;
  contextText?: SelectionContext;
  nativePage?: string;
  nativeRange?: NativePdfRange;
}

type Mode = 'main' | 'extra' | 'color' | 'search' | 'translate' | 'explain';
interface Props {
  bookKey: string;
  fileSha256?: string | null;
  selection: PdfTextSelectionPopup;
  marks: ReturnType<typeof useReadingMarks>;
  labels?: boolean;
  allowCopy: boolean;
  backRef: Ref<() => boolean>;
  close: () => void;
  mark: (value: PdfTextSelectionPopup, color: string, automatic?: boolean) => Promise<void>;
  pane?: RefObject<HTMLElement | null>;
  ask?: (value: PdfTextSelectionPopup) => void;
  thought: (value: PdfTextSelectionPopup) => void;
  share: (value: PdfTextSelectionPopup) => void;
  stage: (value: PdfTextSelectionPopup) => void;
  narrate?: (offset: number) => void;
}

export function pdfMenuPosition(
  { x, y, bottom = y + 28 }: PdfTextSelectionPopup,
  width: number,
  height: number,
) {
  const panel = Math.min(524, width - 16);
  const left = Math.max(8, Math.min(width - panel - 8, x - panel / 2));
  // Leave the actual selection and the two OCR drag handles accessible.
  const above = Math.min(y - 16, height - 8);
  const below = Math.max(bottom + 16, 8);
  const vertical =
    Math.max(above, height - below) < 154
      ? { top: '50%', transform: 'translateY(-50%)', maxHeight: Math.min(330, height - 16) }
      : above >= height - below
        ? { bottom: height - above, maxHeight: above - 8 }
        : { top: below, maxHeight: height - below - 8 };
  return { left, width: panel, ...vertical };
}

export function PdfSelectionMenu({
  bookKey,
  fileSha256,
  selection: original,
  labels = true,
  marks,
  allowCopy,
  backRef,
  close,
  mark,
  pane,
  ask,
  thought,
  share,
  stage,
  narrate,
}: Props) {
  const [history, setHistory] = useState<{ value: PdfTextSelectionPopup; scope?: PdfScope }[]>([{ value: original }]);
  const { value: selection, scope } = history.at(-1)!;
  const [bounds, setBounds] = useState<DOMRect>();
  useLayoutEffect(() => {
    const host = pane?.current;
    if (!host) return setBounds(undefined);
    const update = () => setBounds(host.getBoundingClientRect());
    update();
    const resize = new ResizeObserver(update);
    resize.observe(host);
    return () => resize.disconnect();
  }, [pane]);
  const position = bounds ? pdfMenuPosition({
    ...selection,
    x: selection.x - bounds.left,
    y: selection.y - bounds.top,
    bottom: (selection.bottom ?? selection.y + 28) - bounds.top,
  }, bounds.width, bounds.height) : pdfMenuPosition(selection, window.innerWidth, window.innerHeight);
  if (bounds) {
    position.left += bounds.left;
    if (typeof position.top === 'number') position.top += bounds.top;
    else if (position.top === '50%') position.top = (bounds.top + bounds.height / 2) + 'px';
    else if (typeof position.bottom === 'number') position.bottom += window.innerHeight - bounds.bottom;
  }
  const [mode, setMode] = useState<Mode>('main');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const anchor = decodePdfSelectionAnchor(selection.cfi);
  // Older native readers keep this single anchor, but do not paint ranges over eight pages.
  const legacyPageOnly = !!anchor && anchor.endPage - anchor.startPage + 1 > 8;
  const area = decodePdfRegionAnchor(selection.cfi);
  const canMark = Number.isSafeInteger(selection.pageNumber) &&
    (anchor?.startPage ?? area?.pageNumber) === selection.pageNumber && !!selection.text.trim();
  const auto = useAutomaticSelection(
    anchor && history.length === 1 ? selection.gesture : undefined,
    async () => selection.stillSelected?.() === true,
    () => setMode('translate'),
    anchor && anchor.startPage === anchor.endPage ? () => mark(selection, marks.color, true) : undefined,
  );
  const item = selectionActions(labels);
  const switchMode = (next: Mode) => {
    auto.manual();
    setError('');
    setMode(next === mode ? 'main' : next);
  };
  useImperativeHandle(backRef, () => () => {
    if (mode === 'main') return false;
    switchMode(mode === 'color' || mode === 'search' ? 'extra' : 'main');
    return true;
  });
  const adjust = (kind: PdfScope) => {
    auto.manual();
    const previous = history.at(-2);
    const origin = kind === 'restore' ? previous?.value : kind === 'previous' ? selection : original;
    const updated = origin && adjustPdfSelection(origin, kind);
    if (!updated) {
      setError(kind === 'previous' ? '本页没有可继续添加的上段。' : '当前位置无法调整选文，请重新选择。');
      return;
    }
    setError('');
    if (kind === 'restore') {
      setHistory([...history.slice(0, -2), { value: updated, scope: previous?.scope }]);
    } else if (scope !== kind || updated.cfi !== selection.cfi) {
      setHistory([...history, { value: updated, scope: kind }]);
    }
  };
  const save = async (color: string) => {
    setBusy(true);
    try {
      await mark(selection, color);
    } catch {
      setError('无法保存标记，请重试。');
    } finally {
      setBusy(false);
    }
  };
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(selection.text);
      close();
    } catch {
      setError('无法复制，请检查剪贴板权限或使用 HTTPS。');
    }
  };
  const more = mode === 'extra' || mode === 'color' || mode === 'search';
  const canAdjust = anchor && !!selection.nativeRange;
  const row = 'flex flex-wrap items-center justify-center p-1.5';
  const compact = canMark && ask && allowCopy ? ' @max-[348px]:[&>button]:flex-[0_1_25%]' : '';
  return (
    <div
      data-pdf-selection
      {...auto.events}
      role="group"
      aria-label={ask ? 'PDF 选文操作' : '参考选文操作'}
      className="anx-panel @container fixed z-40 overflow-auto overscroll-contain text-[var(--anx-on-surface)] shadow-xl"
      style={position}
      onMouseDown={(e) => {
        if (e.target instanceof Element && e.target.closest('button')) e.preventDefault();
      }}
    >
      <fieldset disabled={busy} className="min-w-0">
        <div className="flex items-center gap-1 border-b border-[var(--anx-outline-variant)] pl-3">
          <span className="min-w-0 flex-1 truncate text-sm" dir="auto">{selection.text}</span>
          <button type="button" className="grid size-12 shrink-0 place-items-center rounded-full"
            title="关闭选文菜单" aria-label="关闭选文菜单" onClick={close}><X size={18} /></button>
        </div>
        <div role="group" aria-label="首行操作" className={row + compact}>
          {allowCopy && item(Copy, '复制', copy)}
          {canMark && item(NotebookPen, '写想法', () => thought(selection))}
          {item(Languages, '翻译', () => switchMode('translate'), mode === 'translate')}
          {item(BookOpen, '解释', () => switchMode('explain'), mode === 'explain')}
          {ask && item(MessageCircle, '问 AI', () => ask(selection))}
          {canMark &&
            item(marks.markType === 'highlight' ? Highlighter : Underline, '标记', () => save(marks.color))}
          {item(Ellipsis, '更多', () => switchMode(more ? 'main' : 'extra'), more)}
        </div>
        <div className="bg-[var(--anx-surface-container-high)] border-[var(--anx-outline-variant)] not-empty:border-t">
          {mode === 'main' && canAdjust && (
            <div className={row} role="group" aria-label="选文范围">
              {item(TextCursor, '选词', () => adjust('word'), scope === 'word')}
              {item(Text, '整句', () => adjust('sentence'), scope === 'sentence')}
              {item(Pilcrow, '整段', () => adjust('paragraph'), scope === 'paragraph')}
              {item(ArrowUpToLine, '加上段', () => adjust('previous'), scope === 'previous')}
              {item(Undo2, '撤销', () => adjust('restore'), undefined, history.length === 1)}
            </div>
          )}
          {mode === 'main' && area && (
            <p className="px-3 py-2 text-sm">识别区域 · 拖动选区边缘调整范围</p>
          )}
          {legacyPageOnly && mode === 'main' && (
            <p className="px-3 py-2 text-sm">网页会完整保存这段选文。旧版客户端可查看选文、回到起始页，但不能高亮超过 8 页的选文。</p>
          )}
          {mode === 'extra' && (
            <div className={row + (labels ? ' [&>button]:basis-[76px] @max-[420px]:[&>button]:basis-1/3' : '')}
              role="group" aria-label="更多操作">
              {item(Search, '网页搜索', () => switchMode('search'))}
              {item(Share2, '摘录卡', () => share(selection))}
              {canMark && item(Quote, '暂存为出处', () => stage(selection))}
              {canMark && item(Palette, '标记样式', () => switchMode('color'))}
              {anchor && narrate && item(Headphones, '从选中处朗读', () => narrate(anchor.startOffset))}
            </div>
          )}
          {(mode === 'search' || mode === 'color') && (
            <div className="flex items-center px-1">
              <div>{item(ChevronLeft, '返回更多', () => switchMode('extra'))}</div>
              {mode === 'search' ? <SelectionSearch text={selection.text} labels={labels} /> :
                <SelectionPalette marks={marks} labels={labels} reference={!ask} save={save} />}
            </div>
          )}
          {(mode === 'translate' || mode === 'explain') && (
            <SelectionResult
              key={mode}
              bookKey={bookKey}
              allowCopy={allowCopy}
              automatic={auto.automatic}
              source={selection.text}
              context={selection.contextText}
              explain={mode === 'explain'}
              onClose={() => switchMode('main')}
            />
          )}
          {auto.notice && <p role="status" className="px-4 pb-2 text-sm">{auto.notice}</p>}
          {(error || marks.error) && (
            <div role="alert" className="px-4 py-2 text-sm">
              {error || marks.error}
            </div>
          )}
        </div>
        <PassageDiscussions bookKey={bookKey} fileSha256={fileSha256}
          passages={[{ locator: selection.cfi, text: selection.text, nativePage: selection.nativePage }]} />
      </fieldset>
    </div>
  );
}
