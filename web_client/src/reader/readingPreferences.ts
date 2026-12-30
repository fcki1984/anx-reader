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

// Keep the native fields losslessly in cloud settings. Web uses explicit
// buttons and never interprets the nine native tap regions as body actions.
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
  customPageTurnConfig: '2,3,1,2,3,1,2,3,1',
};
