import { useId } from 'react';

// Read sRGB luminance and linearly interpolate from the selected ink to
// paper. The renderer and every export still see the original PDF pixels.
export function paperMatrix(paper: string, ink: string) {
  const values: number[] = [];
  for (const i of [1, 3, 5]) {
    const dark = parseInt(ink.slice(i, i + 2), 16) / 255;
    const gain = parseInt(paper.slice(i, i + 2), 16) / 255 - dark;
    values.push(gain * .2126, gain * .7152, gain * .0722, 0, dark);
  }
  return [...values, 0, 0, 0, 1, 0].join(' ');
}

export function usePdfPaper(enabled: boolean, paper: string, ink: string) {
  const id = 'pdf-paper-' + useId().replace(/[^a-z0-9_-]/gi, '');
  return {
    filter: enabled ? 'url(#' + id + ')' : undefined,
    definition: enabled && (
      <svg aria-hidden className="pointer-events-none absolute size-0" width="0" height="0">
        <defs>
          <filter id={id} x="0%" y="0%" width="100%" height="100%" colorInterpolationFilters="sRGB">
            <feColorMatrix in="SourceGraphic" values={paperMatrix(paper, ink)} result="paper" />
            <feColorMatrix in="SourceGraphic" type="saturate" values="0" result="gray" />
            <feBlend in="SourceGraphic" in2="gray" mode="difference" />
            {/* Leave chromatic pixels intact. Ramp the mask gradually to avoid
                bringing JPEG noise on a neutral scan back as colored specks. */}
            <feColorMatrix values="0 0 0 0 0  0 0 0 0 0  0 0 0 0 0  5 5 5 0 -0.22" result="chroma" />
            <feComposite in="SourceGraphic" in2="chroma" operator="in" />
            <feComposite in2="paper" operator="over" />
          </filter>
        </defs>
      </svg>
    ),
  };
}
