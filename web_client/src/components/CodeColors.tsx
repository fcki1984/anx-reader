import { memo, startTransition, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import type { CodeSample, CodeMark } from './codeColors.worker';

type Job = { sample: CodeSample; done: (marks: CodeMark[]) => void };
const waiting = new Set<Job>();
let active: Job | undefined;
let worker: Worker | undefined;

// Share one grammar set. Only dispatch the next block when the worker is
// free, so intermediate streaming versions can leave the queue unparsed.
function run() {
  if (active || !waiting.size) return;
  const fail = () => {
    worker?.terminate();
    worker = active = undefined;
    waiting.clear();
  };
  try {
    if (!worker) {
      worker = new Worker(new URL('./codeColors.worker.ts', import.meta.url), { type: 'module' });
      worker.onerror = worker.onmessageerror = fail;
      worker.onmessage = ({ data }: MessageEvent<CodeMark[] | null>) => {
        const job = active;
        active = undefined;
        if (job && waiting.delete(job) && data) job.done(data);
        run();
      };
    }
    active = waiting.values().next().value!;
    worker.postMessage(active.sample);
  } catch {
    fail();
  }
}

// A very long block can have thousands of marks. WebKit compares them to
// every line during paint. Find the visible slice by the actual text layout,
// including any line wraps. The worker has already parsed all the syntax.
function visible(node: Text, marks: CodeMark[]) {
  const edge = document.createRange();
  function boundary(after: boolean) {
    let lo = 0, hi = marks.length;
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2);
      const offset = after ? marks[mid][1] : marks[mid][2] - 1;
      edge.setStart(node, offset);
      edge.setEnd(node, offset + 1);
      const box = edge.getBoundingClientRect();
      if (after ? box.top < innerHeight : box.bottom <= 0) lo = mid + 1;
      else hi = mid;
    }
    return lo;
  }
  return [boundary(false), boundary(true)];
}

// Keep one text node for fast layout, copy and turn search. Search highlights
// have higher priority. Each mounted block owns only its own ranges.
function tint(node: Text, marks: CodeMark[]) {
  const owned = new Map<number, [string, StaticRange]>();
  const pre = node.parentElement!.closest('pre')!;
  const trim = (from: number, to: number) => {
    for (const [i, [key, range]] of owned) {
      if (i >= from && i < to) continue;
      const group = CSS.highlights.get(key);
      if (group?.delete(range) && !group.size) CSS.highlights.delete(key);
      owned.delete(i);
    }
  };
  let frame = 0;
  const draw = () => {
    frame = 0;
    if (resize && !pre.offsetHeight) return trim(0, 0);
    const tall = pre.scrollHeight > innerHeight;
    if (tall) window.addEventListener('scroll', schedule, true);
    else window.removeEventListener('scroll', schedule, true);
    const [from, to] = tall ? visible(node, marks) : [0, marks.length];
    trim(from, to);
    for (let i = from; i < to; i++) {
      if (owned.has(i)) continue;
      const [style, startOffset, endOffset] = marks[i];
      const key = 'anx-code-' + style;
      let group = CSS.highlights.get(key);
      if (!group) {
        group = new Highlight();
        group.priority = -1;
        CSS.highlights.set(key, group);
      }
      const range = new StaticRange({ startContainer: node, endContainer: node, startOffset, endOffset });
      group.add(range);
      owned.set(i, [key, range]);
    }
  };
  const schedule = () => { if (!frame) frame = requestAnimationFrame(draw); };
  // A file preview can be hidden or resized while its worker is busy.
  const resize = typeof ResizeObserver !== 'undefined' && new ResizeObserver(schedule);
  const clear = () => {
    if (resize) resize.disconnect();
    window.removeEventListener('scroll', schedule, true);
    window.removeEventListener('resize', schedule);
    if (frame) cancelAnimationFrame(frame);
    trim(0, 0);
  };
  try {
    draw();
    if (resize) resize.observe(pre);
    window.addEventListener('resize', schedule);
    return clear;
  } catch {
    clear();
  }
}

// Browsers without native highlights use ordinary text and styled spans.
function spans(text: string, marks: CodeMark[]) {
  const parts: ReactNode[] = [];
  let at = 0;
  for (const [style, start, end] of marks) {
    if (start > at) parts.push(text.slice(at, start));
    parts.push(<span key={start} className={'hljs-' + style}>{text.slice(start, end)}</span>);
    at = end;
  }
  parts.push(text.slice(at));
  return parts;
}

export default memo(function CodeColors({ text, language }: CodeSample) {
  const root = useRef<HTMLSpanElement>(null);
  const [fallback, setFallback] = useState<CodeSample & { marks: CodeMark[] }>();
  useLayoutEffect(() => {
    const sample = { text, language };
    let clear: (() => void) | undefined;
    const job: Job = { sample, done(marks) {
      const node = root.current?.firstChild;
      if (node instanceof Text && globalThis.CSS?.highlights && typeof Highlight !== 'undefined' &&
          typeof StaticRange !== 'undefined') clear = tint(node, marks);
      if (!clear) startTransition(() => setFallback({ ...sample, marks }));
    } };
    waiting.add(job);
    // Let synchronous replacements unmount before dispatching their text.
    queueMicrotask(run);
    return () => { waiting.delete(job); clear?.(); };
  }, [text, language]);
  return <span ref={root}>{fallback?.text === text && fallback.language === language
    ? spans(text, fallback.marks) : text}</span>;
});
