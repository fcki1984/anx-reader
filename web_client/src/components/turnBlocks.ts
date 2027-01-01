import { useLayoutEffect, useRef, useState } from 'react';
import { flushSync } from 'react-dom';
import type { ListBlock } from './replyBlocks';

// Cards and collapsed maps mount only part of their content. Index their
// parsed text without rendering a second deck or exposing hidden answers.
type Preview = { index: number; answer: boolean };
type Entry = { block: ListBlock; preview: (target?: Preview) => void };
const blocks = new WeakMap<HTMLElement, Entry>();

export function useTurnBlock(block: ListBlock) {
  const ref = useRef<HTMLElement>(null);
  const [preview, setPreview] = useState<Preview>();
  useLayoutEffect(() => {
    const section = ref.current!;
    blocks.set(section, { block, preview: setPreview });
    return () => {
      blocks.delete(section);
    };
  }, [block]);
  return { ref, preview, clear: () => setPreview(undefined) };
}

export type TurnPart = {
  text: string;
  section: HTMLElement;
  part: string;
  index?: number;
};

export function turnParts(section: HTMLElement) {
  const block = blocks.get(section)?.block;
  if (!block) return;
  const parts: TurnPart[] = [{ section, part: 'title', text: block.title }];
  for (const [index, item] of block.items.entries()) {
    parts.push({ section, index, part: String(index), text: item.text });
    if (item.answer) parts.push({ section, index, part: 'answer-' + index, text: item.answer });
  }
  return parts;
}

export function showTurnPart({ section, part, index }: TurnPart) {
  const entry = blocks.get(section);
  const target = () => section.querySelector<HTMLElement>('[data-turn-part="' + part + '"]');
  let reset: (() => void) | undefined;
  if (!target() && entry && index != null) {
    // Measure the newly displayed card or expanded node in this same jump.
    // Never simulate a click, reveal an answer or change the reader's choices.
    flushSync(() => entry.preview({ index, answer: part.startsWith('answer-') }));
    reset = () => entry.preview();
  }
  return {
    node: target()?.firstChild,
    fallback: section,
    reset,
  };
}
