export const infoLabels = {
  none: '无',
  chapterTitle: '章节标题',
  chapterProgress: '章节页码',
  bookProgress: '全书进度',
  battery: '电量',
  time: '时间',
  batteryAndTime: '电量和时间',
};
export type InfoChoice = keyof typeof infoLabels;
export type InfoRow = Record<'left' | 'center' | 'right', InfoChoice> & {
  fontSize: number;
  verticalMargin: number;
  leftMargin: number;
  rightMargin: number;
};
export type ReadingInfo = Record<'header' | 'footer', InfoRow>;
const blank: InfoRow = {
  left: 'none',
  center: 'none',
  right: 'none',
  fontSize: 10,
  verticalMargin: 0,
  leftMargin: 20,
  rightMargin: 20,
};
export const defaultInfo: ReadingInfo = {
  header: { ...blank, left: 'chapterTitle' },
  footer: { ...blank, left: 'batteryAndTime', center: 'chapterProgress', right: 'bookProgress' },
};

export function readingInfo(data: Record<string, unknown>): ReadingInfo | undefined {
  const result = { ...defaultInfo };
  let valid = false;
  for (const section of ['header', 'footer'] as const) {
    const row = data[section];
    if (!row || typeof row !== 'object' || Array.isArray(row)) continue;
    valid = true;
    const parsed = { ...blank };
    for (const [k, v] of Object.entries(row)) {
      if (k === 'left' || k === 'center' || k === 'right') {
        if (typeof v !== 'string' || !Object.hasOwn(infoLabels, v)) return;
        parsed[k] = v as InfoChoice;
      } else if (k === 'fontSize' || k === 'verticalMargin' || k === 'leftMargin' || k === 'rightMargin') {
        if (!(typeof v === 'number' && (k === 'fontSize' ? v >= 8 && v <= 24 : v >= 0 && v <= 80))) return;
        parsed[k] = v;
      } else return;
    }
    result[section] = parsed;
  }
  if (valid) return result;
}

// Native PageTurningType indices, row by row from the top left.
export const tapActions = ['无操作', '下一页', '上一页', '菜单'] as const;
export const tapPresets = [
  '2,3,1,2,3,1,2,3,1',
  '2,2,1,2,3,1,2,1,1',
  '2,2,1,2,3,1,1,1,1',
  '3,3,3,2,1,1,2,1,1',
  '1,3,1,1,2,1,1,1,1',
];
export interface PageTaps {
  pageTurnMode: 'simple' | 'custom';
  pageTurningType: number;
  swapPageTurnArea: boolean;
  customPageTurnConfig: string;
}
export const defaultTaps: PageTaps = {
  pageTurnMode: 'simple',
  pageTurningType: 0,
  swapPageTurnArea: false,
  customPageTurnConfig: tapPresets[0],
};
export function tapMap(cfg: Partial<PageTaps>) {
  const custom = cfg.pageTurnMode === 'custom';
  const map = custom ? cfg.customPageTurnConfig : tapPresets[cfg.pageTurningType ?? 0];
  const cells = map && /^[0-3](,[0-3]){8}$/.test(map) ? map : tapPresets[0];
  return cells
    .split(',')
    .map(Number)
    .map((v) => (!custom && cfg.swapPageTurnArea && (v === 1 || v === 2) ? 3 - v : v));
}
export function pageTap(cfg: Partial<PageTaps>, x: number, y: number) {
  const part = (v: number) => (v < 0.33 ? 0 : v < 0.66 ? 1 : 2);
  return tapMap(cfg)[part(x) + 3 * part(y)];
}

export type EpubTap = {
  x: number;
  y: number;
  width: number;
  source?: 'touch' | 'mouse' | 'text';
  margins?: { left: number; right: number; em: number };
};

export function pageEdgeWidth(width: number, touch: boolean) {
  return touch ? width * 0.18 : Math.min(width * 0.06, 56);
}

export function epubPageTap(cfg: Partial<PageTaps>, { x, y, width, source, margins }: EpubTap) {
  // The actual margins can extend into the middle third in scrolling mode.
  // Reserve two characters next to the text, or half of a narrow margin.
  if (source === 'mouse' && margins && cfg.pageTurnMode !== 'custom' && !cfg.pageTurningType) {
    const right = x >= 0.5;
    const margin = right ? margins.right : margins.left;
    // A pane can start on a half-pixel while mouse positions are integers.
    const active = Math.max(Math.ceil(margin / 2), margin - 2 * margins.em);
    const edge = Math.min(margin, active) / width;
    if (edge > 0 && (right ? x >= 1 - edge : x <= edge)) return pageTap(cfg, right ? 1 : 0, y);
    if (right ? x > 1 - margin / width : x < margin / width) return 0;
    return pageTap(cfg, x, y) === 3 ? 3 : 0;
  }
  const action = pageTap(cfg, x, y);
  if (action !== 1 && action !== 2) return action;
  // A double-click starts with an ordinary click. Let the browser select
  // the word, even if a narrow margin puts it inside the turn strip.
  if (source === 'text') return 0;
  if (cfg.pageTurnMode === 'custom' || cfg.pageTurningType) return action;
  // Foliate normalizes x over the whole view, never an individual column.
  const edge = pageEdgeWidth(width, source === 'touch') / width;
  return x <= edge || x >= 1 - edge ? action : 0;
}
