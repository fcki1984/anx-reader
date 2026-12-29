import { pageEdgeWidth, pageTap } from './readingPreferences';

export function pdfPageTap(
  config: Parameters<typeof pageTap>[0],
  pointer: string,
  width: number,
  height: number,
  x: number,
  y: number,
) {
  if (width <= 0 || height <= 0 || x < 0 || x > width || y < 0 || y > height) return 0;
  const action = pageTap(config, x / width, y / height);
  if (action !== 1 && action !== 2) return action;
  if (config.pageTurnMode === 'custom' || config.pageTurningType) return action;
  const edge = pageEdgeWidth(width, pointer === 'touch');
  return x <= edge || width - x <= edge ? action : 0;
}

export const pdfTapExcluded = (target: EventTarget | null) =>
  !(target instanceof Element) || !!target.closest(
    'button,a,input,textarea,select,[contenteditable="true"],[data-pdf-offset],.anx-pdf-text-layer span,[data-pdf-selection]',
  );
