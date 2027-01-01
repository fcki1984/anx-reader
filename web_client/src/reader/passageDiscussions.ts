import { collapse, compare, parse } from '../../../assets/foliate-js/src/epubcfi.js';
import { decodePdfRegionAnchor, decodePdfSelectionAnchor, encodePdfSelectionAnchor } from './locators';

function epubRange(locator: string) {
  if (!/^epubcfi\(\/.*!.*\)$/.test(locator)) return;
  try {
    const range = parse(locator);
    if (!('parent' in range)) return;
    const start = collapse(range);
    const end = collapse(range, true);
    for (const point of [start, end]) {
      if (point.length !== 2 || !point.every(path => path.length && path.every(step =>
        Number.isSafeInteger(step.index) && step.index >= 0))) return;
      if (!Number.isSafeInteger(point.at(-1)?.at(-1)?.offset)) return;
    }
    if (compare(start, end) < 0) return { start, end };
  } catch {
    // Older notes can have page-only or incomplete locators. A page, chapter
    // or repeated sentence alone cannot identify the original selection.
  }
}

export type Passage = { locator: string; text: string; nativePage?: string };
type Source = string | { page: number; text: string };
export type PassageQuestion = {
  sessionId: string; title?: string; archived?: boolean;
  messageId: string; turn: number; version: number; snippet: string;
  locators: Source[];
  answers: { answerId: string; version: number; locators: Source[] }[];
};

const meaningful = (s: string) => /[\p{L}\p{N}][\s\S]*[\p{L}\p{N}]/u.test(s);
// Identical verified ranges can name a single glyph. A single character
// merely shared by adjacent passages still cannot establish a link.
const singleGlyph = (s: string) => /^[\p{L}\p{N}]\p{M}*$/u.test(s.trim());
type Point = { node: string; offset: number };

function substantial(text: string | undefined, first: Point, last: Point, start: Point, end: Point) {
  if (text === undefined) return true;
  if (first.node === last.node && last.offset - first.offset < 2) return false;
  const from = first.node === start.node ? first.offset - start.offset :
    first.node === end.node ? Math.max(0, text.length - (end.offset - first.offset)) : 0;
  const to = last.node === start.node ? last.offset - start.offset :
    last.node === end.node ? text.length - (end.offset - last.offset) : text.length;
  return meaningful(text.slice(from, Math.max(0, to)));
}

function point(path: ReturnType<typeof collapse>): Point {
  return { node: path.map(p => p.map(step => step.index).join('/')).join('!'), offset: path.at(-1)!.at(-1)!.offset! };
}

// Half-open bounds exclude adjacent sentences. A punctuation mark or one
// common character at the edge of two passages is not enough to link them.
export function overlaps(locator: string, selected?: string) {
  const text = decodePdfSelectionAnchor(locator);
  if (text) return (other: string) => {
    const b = decodePdfSelectionAnchor(other);
    if (!b || text.startPage > b.endPage || b.startPage > text.endPage ||
      (text.startPage === b.endPage && text.startOffset >= b.endOffset) ||
      (b.startPage === text.endPage && b.startOffset >= text.endOffset)) return false;
    if (selected && singleGlyph(selected) && b.startPage === text.startPage && b.endPage === text.endPage &&
        b.startOffset === text.startOffset && b.endOffset === text.endOffset) return true;
    const start = { node: String(text.startPage), offset: text.startOffset };
    const end = { node: String(text.endPage), offset: text.endOffset };
    const first = b.startPage > text.startPage || (b.startPage === text.startPage && b.startOffset > text.startOffset)
      ? { node: String(b.startPage), offset: b.startOffset } : start;
    const last = b.endPage < text.endPage || (b.endPage === text.endPage && b.endOffset < text.endOffset)
      ? { node: String(b.endPage), offset: b.endOffset } : end;
    return substantial(selected, first, last, start, end);
  };
  const rect = decodePdfRegionAnchor(locator);
  if (rect) return (other: string) => {
    const b = decodePdfRegionAnchor(other);
    if (!b || rect.pageNumber !== b.pageNumber) return false;
    if (selected !== undefined && !meaningful(selected)) {
      return singleGlyph(selected) && rect.left === b.left && rect.right === b.right &&
        rect.top === b.top && rect.bottom === b.bottom;
    }
    // OCR boxes often touch across adjoining lines. Require that the center
    // of the smaller span lies inside the larger one along each axis.
    const shares = (lo: number, hi: number, left: number, right: number) => {
      const center = hi - lo <= right - left ? (lo + hi) / 2 : (left + right) / 2;
      return Math.max(lo, left) <= center && center <= Math.min(hi, right);
    };
    return shares(rect.left, rect.right, b.left, b.right) && shares(rect.top, rect.bottom, b.top, b.bottom);
  };
  const range = epubRange(locator);
  if (range) return (other: string) => {
    const b = epubRange(other);
    if (!b || compare(range.start, b.end) >= 0 || compare(b.start, range.end) >= 0) return false;
    if (selected && singleGlyph(selected) && compare(range.start, b.start) === 0 && compare(range.end, b.end) === 0)
      return true;
    const first = compare(range.start, b.start) >= 0 ? range.start : b.start;
    const last = compare(range.end, b.end) <= 0 ? range.end : b.end;
    return substantial(selected, point(first), point(last), point(range.start), point(range.end));
  };
}

// A native PDF text layer is authoritative for the browser's offsets. Ignore
// whitespace differences, keeping an offset map back to the original page.
function pdfSource(source: Exclude<Source, string>, page: string) {
  const needle = source.text.replace(/\s/g, '');
  if (!meaningful(needle)) return;
  const content = page.replace(/\s/g, '');
  const i = content.indexOf(needle);
  if (i < 0 || content.lastIndexOf(needle) !== i) return;
  const offsets = [...page.matchAll(/\S/g)].map(m => m.index);
  return encodePdfSelectionAnchor({ startPage: source.page, startOffset: offsets[i], endOffset: offsets[i + needle.length - 1] + 1 });
}

export function discussionMatches(questions: PassageQuestion[], passages: Passage[]) {
  const ranges = passages.map(({locator, text, nativePage}) => {
    const test = overlaps(locator, text);
    const page = nativePage && decodePdfSelectionAnchor(locator)?.startPage;
    return (source: Source) => {
      const other = typeof source === 'string' ? source :
        nativePage && source.page === page && pdfSource(source, nativePage);
      return !!other && test?.(other);
    };
  });
  const matches = (source: Source) => ranges.some(test => test(source));
  return questions.flatMap(question => {
    if (question.locators.some(matches)) return [question];
    const answers = question.answers.filter(answer => answer.locators.some(matches));
    return answers.length ? [{...question, answers}] : [];
  });
}
