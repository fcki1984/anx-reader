import { ArrowLeft, Columns2, List, MessageSquare, Minus, Plus, Scan, ScanText, Search,
  SlidersHorizontal, Sparkles, Volume2 } from 'lucide-react';
import type { ReactNode } from 'react';
import type { AiTurn } from '../api/types';
import { ReplyBadge } from '../components/BackgroundReply';
import { ReadingAlert } from '../components/ReadingSyncStatus';
import { HistoryButtons } from './BookNavigation';

// Match the EPUB toolbar and its focus order. Only the two format-specific
// slots after parallel reading differ. The last button is the shared book menu.
const tools = [
  ['compare', Columns2, '并排阅读'],
  ['ocr', ScanText, '识别与校正'],
  ['region', Scan, '框选批注'],
  ['search', Search, '书内搜索'],
  ['ai', Sparkles, '书内 AI 对话'],
  ['notes', MessageSquare, '笔记与想法'],
  ['tts', Volume2, '朗读'],
  ['display', SlidersHorizontal, '阅读设置'],
  ['toc', List, '目录与书签'],
] as const;

export function PdfToolbar({ title, page, total, exit, history, more, replyAlert, actions, panel, region, speech }: {
  title: string; page: number; total: number;
  exit: { leave: () => void; label: string };
  history: Parameters<typeof HistoryButtons>[0];
  more: ReactNode;
  replyAlert?: AiTurn;
  actions: Record<(typeof tools)[number][0], () => void>;
  panel: string;
  region: boolean;
  speech: boolean;
}) {
  return (
    <header className="anx-pdf-toolbar">
      <div className="anx-pdf-heading">
        <button type="button" onClick={exit.leave} title={exit.label} aria-label={exit.label}><ArrowLeft size={20} /></button>
        <div className="min-w-0 flex-1">
          <div className="truncate text-[15px] font-semibold">{title}</div>
          <div className="truncate text-xs text-[var(--anx-on-surface-variant)]">
            PDF · 第 {page} / {total || '…'} 页
            {total > 0 ? ' (' + Math.round(page / total * 100) + '%)' : ''}
          </div>
        </div>
        <HistoryButtons {...history} />
        <ReadingAlert />
      </div>
      <div className="anx-pdf-actions" role="group" aria-label="PDF 阅读操作">
        {tools.map(([id, Icon, label]) => {
          const pressed = id === 'region' ? region : id === 'tts' ? speech : undefined;
          const expanded = pressed === undefined && id !== 'compare' ? panel === id : undefined;
          return (
            <button type="button" className="relative" key={id} title={label} aria-label={label}
              data-pdf-tool={id} data-testid={id === 'region' ? 'pdf-region-mode-btn' : undefined}
              aria-pressed={pressed} aria-expanded={expanded} onClick={actions[id]}>
              <Icon size={19} aria-hidden />
              {id === 'ai' && <ReplyBadge turn={replyAlert} />}
            </button>
          );
        })}
        {more}
      </div>
    </header>
  );
}

export type PdfFitMode = 'fit-width' | 'fit-page' | 'manual';
export type PdfScale = { fit: PdfFitMode; zoom: number };

// Use the actual rendered scale as the starting point after fitting, including
// a cropped or rotated page. Do not silently jump back to a prior manual zoom.
export function manualPdfZoom(scale: number, step: number): PdfScale {
  return { fit: 'manual', zoom: Math.min(3, Math.max(0.1, Math.round((scale + step) * 100) / 100)) };
}

export function PdfZoomControls({ fit, zoom, change, reference = false }: PdfScale & {
  change: (scale: PdfScale) => void; reference?: boolean;
}) {
  const title = (label: string) => (reference ? '参考页' : '') + label;
  return (
    <div role="group" aria-label={title('缩放')} className="anx-pdf-zoom">
      <button type="button" title={title('缩小')} aria-label={title('缩小')} disabled={zoom <= 0.1}
        onClick={() => change(manualPdfZoom(zoom, -0.1))}><Minus size={17} /></button>
      <button type="button" title={title('恢复原始比例')} aria-label={title('恢复原始比例')}
        onClick={() => change({ fit: 'manual', zoom: 1 })}>
        {Math.round(zoom * 100)}%
      </button>
      <button type="button" title={title('放大')} aria-label={title('放大')} disabled={zoom >= 3}
        onClick={() => change(manualPdfZoom(zoom, 0.1))}><Plus size={17} /></button>
      {([['fit-width', '适宽'], ['fit-page', '适页']] as const).map(([mode, label]) => (
        <button type="button" key={mode} title={title(label)} aria-label={title(label)}
          aria-pressed={fit === mode} onClick={() => change({ fit: mode, zoom: 1 })}>{label}</button>
      ))}
    </div>
  );
}
