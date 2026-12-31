import { useEffect, useMemo, useRef, useState, type PointerEvent } from 'react';
import { encodePdfRegionAnchor, type PdfRegionAnchor } from './locators';
import { rotateBox } from './pdfText';
import type { OcrPage } from './PdfOcr';
import { ocrText, pdfMatches } from './pdfSearch';

export function glyphs(pageNumber: number, ocr: OcrPage) {
  let nextLine = 0;
  return ocr.lines.flatMap(({ text, box: [left, top, right, bottom], charBoxes }, line) => {
    let offset = nextLine;
    nextLine += text.length + 1;
    if (right <= left || bottom <= top) return [];
    const letters = Array.from(text);
    const vertical = bottom - top > 2 * (right - left);
    return letters.map((text, i) => {
      const a = i / letters.length,
        b = (i + 1) / letters.length;
      const [l, t, r, d] =
        charBoxes?.length === letters.length
          ? charBoxes[i]
          : vertical
            ? [left, top + (bottom - top) * a, right, top + (bottom - top) * b]
            : [left + (right - left) * a, top, left + (right - left) * b, bottom];
      const start = offset;
      offset += text.length;
      return { line, text, start, box: { pageNumber, left: l, top: t, right: r, bottom: d } };
    });
  });
}
function bounds(a: PdfRegionAnchor, b: PdfRegionAnchor) {
  return {
    pageNumber: a.pageNumber,
    left: Math.min(a.left, b.left),
    top: Math.min(a.top, b.top),
    right: Math.max(a.right, b.right),
    bottom: Math.max(a.bottom, b.bottom),
  };
}
function style(rect: PdfRegionAnchor) {
  return {
    left: rect.left * 100 + '%',
    top: rect.top * 100 + '%',
    width: (rect.right - rect.left) * 100 + '%',
    height: (rect.bottom - rect.top) * 100 + '%',
  };
}
type Popup = { pageNumber: number; text: string; cfi: string; x: number; y: number; bottom: number };
export function PdfOcrSelection({
  pageNumber,
  ocr,
  rotation,
  query,
  onSelect,
  selection,
}: {
  pageNumber: number;
  ocr: OcrPage;
  rotation: number;
  query: string;
  onSelect: (selection: Popup) => void;
  selection?: string;
}) {
  const letters = useMemo(() => glyphs(pageNumber, ocr), [pageNumber, ocr]);
  const fullText = useMemo(() => ocrText(ocr), [ocr]);
  const [picked, setPicked] = useState<{ start: number; end: number; cfi: string }>();
  const drag = useRef<{
    start: number;
    end: number;
    leading?: boolean;
    x: number;
    y: number;
    moving: boolean;
    pointer: number;
    hold?: number;
  } | null>(null);
  function cancel() {
    window.clearTimeout(drag.current?.hold);
    drag.current = null;
  }
  useEffect(() => cancel, []);
  const root = useRef<HTMLDivElement>(null);
  function range(start: number, end: number) {
    const boxes = new Map<number, PdfRegionAnchor>();
    // Use page offsets rather than rejoining only positioned glyphs. A line
    // without a trustworthy box can still lie inside a multi-line selection.
    const text = fullText.slice(letters[start].start, letters[end].start + letters[end].text.length);
    for (const glyph of letters.slice(start, end + 1)) {
      const old = boxes.get(glyph.line);
      boxes.set(glyph.line, old ? bounds(old, glyph.box) : glyph.box);
    }
    const marks = [...boxes.values()];
    return { text, marks, anchor: marks.length ? marks.reduce(bounds) : undefined };
  }
  function select(start: number, end: number, final: boolean) {
    const { text, anchor } = range(start, end);
    if (!anchor || !text.trim() || !root.current) return;
    const cfi = encodePdfRegionAnchor(anchor);
    setPicked({ start, end, cfi });
    if (!final) return;
    const box = root.current.getBoundingClientRect();
    const r = rotateBox(anchor, rotation);
    onSelect({
      pageNumber,
      text,
      cfi,
      x: box.left + ((r.left + r.right) * box.width) / 2,
      y: box.top + r.top * box.height,
      bottom: box.top + r.bottom * box.height,
    });
  }
  function closest(e: PointerEvent) {
    const page = root.current!.getBoundingClientRect();
    let best = Infinity,
      idx = 0;
    for (const [i, g] of letters.entries()) {
      const box = rotateBox(g.box, rotation);
      const x = e.clientX - page.left,
        y = e.clientY - page.top;
      if (
        x >= box.left * page.width &&
        x <= box.right * page.width &&
        y >= box.top * page.height &&
        y <= box.bottom * page.height
      )
        return i;
      const d =
        (x - (page.width * (box.left + box.right)) / 2) ** 2 +
        (y - (page.height * (box.top + box.bottom)) / 2) ** 2;
      if (d < best) {
        best = d;
        idx = i;
      }
    }
    return idx;
  }
  const begin = (e: PointerEvent, leading?: boolean) => {
    cancel();
    if (!e.isPrimary || e.button !== 0) return;
    if (leading !== undefined) e.stopPropagation();
    e.currentTarget.setPointerCapture(e.pointerId);
    const i = closest(e);
    drag.current = {
      start: leading === undefined ? i : picked!.start,
      end: leading === undefined ? i : picked!.end,
      leading,
      x: e.clientX,
      y: e.clientY,
      moving: leading !== undefined,
      pointer: e.pointerId,
    };
    if (e.pointerType === 'touch' && leading === undefined) {
      // Keep native scrolling and pinch zoom enabled on the whole page.
      // Only the two explicit selection handles take over touch dragging.
      const current = drag.current;
      current.hold = window.setTimeout(() => {
        current.hold = undefined;
        current.moving = true;
        select(i, i, false);
      }, 450);
    }
  };
  const enabled = picked && (drag.current?.moving || picked.cfi === selection);
  const marks = enabled ? range(picked.start, picked.end).marks : [];
  return (
    <div
      ref={root}
      className="absolute inset-0 pointer-events-none z-[3]"
      onPointerMove={(e) => {
        const d = drag.current;
        if (!d || d.pointer !== e.pointerId) return;
        const distance = Math.hypot(e.clientX - d.x, e.clientY - d.y);
        if (d.hold !== undefined) {
          if (distance > 8) cancel();
          return;
        }
        if (!d.moving && distance < 3) return;
        d.moving = true;
        const i = closest(e);
        if (d.leading === true) d.start = Math.min(i, d.end);
        else d.end = d.leading === false ? Math.max(d.start, i) : i;
        select(Math.min(d.start, d.end), Math.max(d.start, d.end), false);
      }}
      onPointerCancel={() => {
        cancel();
        setPicked(undefined);
      }}
      onPointerUp={(e) => {
        const d = drag.current;
        if (!d || d.pointer !== e.pointerId) return;
        cancel();
        if (d.moving) {
          e.stopPropagation();
          select(Math.min(d.start, d.end), Math.max(d.start, d.end), true);
        }
      }}
    >
      {ocr.lines.map(({ text, box: [left, top, right, bottom] }, line) => {
        if (!text.trim() || right <= left || bottom <= top) return null;
        const rect = rotateBox({ pageNumber, left, top, right, bottom }, rotation);
        const match = !pdfMatches(text, query.trim()).next().done;
        return (
          <span
            key={line}
            role="img"
            aria-label={'识别行 · ' + text}
            className="absolute pointer-events-auto cursor-text select-none"
            style={{ ...style(rect), backgroundColor: match ? '#facc1570' : undefined }}
            onPointerDown={(e) => begin(e)}
          />
        );
      })}
      {marks.map((mark, i) => (
        <span key={i} className="absolute bg-sky-400/40" style={style(rotateBox(mark, rotation))} />
      ))}
      {marks.length > 0 &&
        [true, false].map((leading) => {
          const mark = marks[leading ? 0 : marks.length - 1];
          const x = leading ? mark.left : mark.right,
            y = leading ? mark.top : mark.bottom;
          const point = rotateBox({ pageNumber, left: x, right: x, top: y, bottom: y }, rotation);
          return (
            <button
              key={String(leading)}
              className="absolute touch-none pointer-events-auto rounded-full border-4 border-transparent bg-clip-padding bg-blue-600"
              aria-label={leading ? '调整识别选区起点' : '调整识别选区终点'}
              style={{
                left: point.left * 100 + '%',
                top: point.top * 100 + '%',
                width: 24,
                height: 24,
                transform: 'translate(-50%,-50%)',
              }}
              onPointerDown={(e) => begin(e, leading)}
            />
          );
        })}
    </div>
  );
}
