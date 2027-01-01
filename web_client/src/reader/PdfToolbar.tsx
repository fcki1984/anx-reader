import { ReplyBadge } from '../components/BackgroundReply';
import type { AiTurn } from '../api/types';
import { ArrowLeft, AudioLines, BookOpen, Columns2, PanelRightOpen, Grid, Highlighter, List, RotateCw, Scan,
  ScanText, Search, Settings2, Sparkles, Square, SunMoon, ZoomIn, ZoomOut } from 'lucide-react';
import type { ReactNode } from 'react';
import { ReadingAlert } from '../components/ReadingSyncStatus';
import { HistoryButtons } from './BookNavigation';

const ids = ['zoomOut', 'fit', 'zoomIn', 'layout', 'filter', 'region', 'rotate', 'tts',
  'ocr', 'ai', 'notes', 'search', 'display', 'thumbs', 'compare', 'toc'] as const;
type Id = (typeof ids)[number];
const priority: Id[] = ['zoomOut', 'fit', 'zoomIn', 'ocr', 'search', 'toc',
  'compare', 'layout', 'filter', 'region', 'rotate', 'tts', 'ai', 'notes', 'display', 'thumbs'];

// Reserve a full hit target for every control, including conditional warnings
// and jump history. Never use CSS order: DOM and focus follow the visible rows.
export function pdfToolbarPlan(width: number, history: boolean, warning: boolean) {
  const capacity = Math.floor((width - 8) / 44);
  const twoRows = width < 1024;
  const leading = history ? 3 : 1;
  const trailing = warning ? 2 : 1;
  const count = Math.max(0, capacity * (twoRows ? 2 : 1) - leading - trailing);
  const available = new Set(priority.slice(0, count));
  const shown = ids.filter((id) => available.has(id));
  const split = twoRows ? Math.max(0, Math.min(8, capacity - leading, shown.length)) : shown.length;
  return {
    top: shown.slice(0, split),
    bottom: shown.slice(split),
    extra: ids.filter((id) => !available.has(id)),
    twoRows,
    labels: width >= 1100 || (twoRows && width >= 720),
  };
}

type ToolProps = {
  replyAlert?: AiTurn;
  actions: Record<Id, () => void>;
  prefs: {
    fit: string; zoom: number; layout: string; tone: string;
  };
  panel: string;
  region: boolean;
  speech: boolean;
};

function Tool({ id, replyAlert, actions, prefs, panel, region, speech, labels, close }: ToolProps & {
  id: Id; labels?: boolean; close?: () => void;
}) {
  const layout = prefs.layout === 'double' ? '双页' : prefs.layout === 'scroll' ? '滚动' : '单页';
  const tone = prefs.tone === 'normal' ? '原色' : prefs.tone === 'sepia' ? '护眼' : prefs.tone === 'theme' ? '随主题' : '深色';
  const fit = prefs.fit === 'fit-width' ? '适宽' : prefs.fit === 'fit-page' ? '适页' : Math.round(prefs.zoom * 100) + '%';
  const [Icon, title, caption] = ({
    zoomOut: [ZoomOut, '缩小'],
    fit: [null, '切换适宽/适页', fit],
    zoomIn: [ZoomIn, '放大'],
    layout: [layout === '双页' ? Columns2 : layout === '滚动' ? BookOpen : Square, '切换单页/双页/连续滚动', layout],
    filter: [SunMoon, '切换护眼/深色滤镜', tone],
    region: [Scan, '框选区域批注（适配扫描版 PDF，与设备端坐标互认）', region ? '取消框选' : '框选批注'],
    rotate: [RotateCw, '顺时针旋转 90°'],
    tts: [AudioLines, '朗读'],
    ocr: [ScanText, '识别与校正'],
    ai: [Sparkles, 'AI 对话'],
    notes: [Highlighter, '笔记与批注'],
    search: [Search, '搜索'],
    display: [Settings2, '阅读设置'],
    thumbs: [Grid, '缩略图'],
    compare: [PanelRightOpen, '并排阅读'],
    toc: [List, '目录'],
  } as const)[id];
  const expanded = id !== 'compare' && ids.indexOf(id) >= ids.indexOf('ocr') ? panel === id : undefined;
  const pressed = id === 'region' ? region : id === 'tts' ? speech : undefined;
  const label = id === 'filter' ? '背景 · ' + tone : id === 'layout' ? '页面布局 · ' + layout :
    id === 'fit' ? '切换适宽/适页 · ' + fit : caption || title;
  return (
    <button type="button" className="relative" title={title} aria-label={label} data-pdf-tool={id} data-caption={labels && caption && Icon ? true : undefined}
      data-testid={id === 'region' ? 'pdf-region-mode-btn' : undefined}
      aria-expanded={expanded} aria-pressed={pressed}
      onClick={() => { close?.(); actions[id](); }}>
      {Icon && (labels || close || !caption || id === 'region') && <Icon size={18} />}
      {id === 'ai' && <ReplyBadge turn={replyAlert} />}
      {close ? label : (labels || id !== 'region') && caption}
    </button>
  );
}

type Plan = ReturnType<typeof pdfToolbarPlan>;
export function PdfExtraTools({ plan, close, ...props }: ToolProps & { plan: Plan; close: () => void }) {
  if (!plan.extra.length) return null;
  return (
    <div className="anx-pdf-extra" role="group" aria-label="更多 PDF 工具">
      {plan.extra.map((id) => <Tool key={id} id={id} close={close} {...props} />)}
    </div>
  );
}

export function PdfToolbar({ plan, title, page, total, exit, history, more, ...props }: ToolProps & {
  plan: Plan; title: string; page: number; total: number;
  exit: { leave: () => void; label: string };
  history: Parameters<typeof HistoryButtons>[0];
  more: ReactNode;
}) {
  const items = (row: Id[]) => row.map((id) => <Tool key={id} id={id} {...props} labels={plan.labels} />);
  const trailing = <><ReadingAlert />{more}</>;
  return (
    <header className="anx-pdf-toolbar" data-rows={plan.twoRows ? 2 : 1}>
      <div className="anx-pdf-row">
        <button type="button" onClick={exit.leave} title={exit.label}><ArrowLeft size={19} /></button>
        <div className="anx-pdf-title">
          <div className="truncate text-[15px] font-semibold">{title}</div>
          <div className="truncate text-xs text-[var(--anx-on-surface-variant)]">
            PDF · 第 {page} / {total || '…'} 页
            {total > 0 ? ' (' + Math.round(page / total * 100) + '%)' : ''}
          </div>
        </div>
        <HistoryButtons {...history} />
        {items(plan.top)}
        {!plan.twoRows && trailing}
      </div>
      {plan.twoRows && <div className="anx-pdf-row">{items(plan.bottom)}{trailing}</div>}
    </header>
  );
}
