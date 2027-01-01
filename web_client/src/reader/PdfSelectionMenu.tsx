import { PassageDiscussions } from './PassageDiscussions';
import { useImperativeHandle, useState, type Ref } from 'react';
import {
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
  Quote,
  Search,
  Share2,
  Underline,
  X,
} from 'lucide-react';
import { decodePdfRegionAnchor, decodePdfSelectionAnchor } from './locators';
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
  contextText?: string;
  nativePage?: string;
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
  mark: (color: string, automatic?: boolean) => Promise<void>;
  ask: () => void;
  thought: () => void;
  share: () => void;
  stage: () => void;
  narrate: (offset: number) => void;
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
  selection,
  labels = true,
  marks,
  allowCopy,
  backRef,
  close,
  mark,
  ask,
  thought,
  share,
  stage,
  narrate,
}: Props) {
  const [mode, setMode] = useState<Mode>('main');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const anchor = decodePdfSelectionAnchor(selection.cfi);
  // Frozen PdfAnnotationManager.maxCrossPageSpan. OCR is a single-page rectangle.
  const tooLong = !!anchor && anchor.endPage - anchor.startPage + 1 > 8;
  const canMark = !tooLong && !!(anchor || decodePdfRegionAnchor(selection.cfi));
  const auto = useAutomaticSelection(
    anchor ? selection.gesture : undefined,
    async () => selection.stillSelected?.() === true,
    () => setMode('translate'),
    anchor && anchor.startPage === anchor.endPage ? () => mark(marks.color, true) : undefined,
  );
  const item = selectionActions(labels);
  const switchMode = (next: Mode) => {
    auto.manual();
    setError('');
    setMode(next === mode ? 'main' : next);
  };
  useImperativeHandle(backRef, () => () => {
    if (mode === 'main') return false;
    switchMode(mode === 'color' ? 'extra' : 'main');
    return true;
  });
  const save = async (color: string) => {
    setBusy(true);
    try {
      await mark(color);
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
  const more = mode === 'extra' || mode === 'color';
  return (
    <div
      data-pdf-selection
      {...auto.events}
      role="group"
      aria-label="PDF 选文操作"
      className="anx-panel @container fixed z-40 overflow-auto overscroll-contain text-[var(--anx-on-surface)] shadow-xl"
      style={pdfMenuPosition(selection, window.innerWidth, window.innerHeight)}
    >
      <fieldset disabled={busy} className="min-w-0">
        <div className="flex flex-wrap justify-center p-1.5 @max-[496px]:[&>button]:flex-[0_1_20%]">
          {allowCopy && item(Copy, '复制', copy)}
          {item(MessageCircle, '问 AI', ask)}
          {item(Search, '网页搜索', () => switchMode('search'), mode === 'search', false, undefined, '搜索')}
          {item(Languages, '翻译', () => switchMode('translate'), mode === 'translate')}
          {item(BookOpen, '解释', () => switchMode('explain'), mode === 'explain')}
          {anchor &&
            item(
              Headphones,
              '从选中处朗读',
              () => narrate(anchor.startOffset),
              undefined,
              false,
              undefined,
              '朗读',
            )}
          {canMark && item(NotebookPen, '写想法', thought)}
          {canMark &&
            item(marks.markType === 'highlight' ? Highlighter : Underline, '标记', () => save(marks.color))}
          {item(Ellipsis, '更多', () => switchMode(more ? 'main' : 'extra'), more)}
          {item(X, '关闭选文菜单', close, undefined, false, undefined, '关闭')}
        </div>
        <div className="bg-[var(--anx-surface-container-high)] border-[var(--anx-outline-variant)] not-empty:border-t">
          {tooLong && (
            <p className="px-3 py-2 text-sm">选文超过 8 页，请缩小范围后再标记、写想法或暂存出处。</p>
          )}
          {mode === 'extra' && (
            <div className="flex flex-wrap justify-center p-1.5">
              {item(Share2, '摘录分享卡', share)}
              {canMark && item(Quote, '暂存为出处', stage)}
              {canMark && item(Palette, '标记样式', () => switchMode('color'))}
            </div>
          )}
          {mode === 'search' && <SelectionSearch text={selection.text} labels={labels} />}
          {mode === 'color' && (
            <div className="flex items-center px-1">
              <div>{item(ChevronLeft, '返回更多', () => switchMode('extra'))}</div>
              <SelectionPalette marks={marks} labels={labels} save={save} />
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
