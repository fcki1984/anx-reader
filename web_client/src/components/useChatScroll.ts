import { sessionsRemoved } from '../api/sessionChoice';
import { cloudState } from '../api/cloudState';
import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import { flushSync } from 'react-dom';
import { libraryStorageKey } from '../api/client';
import { previewTurnDisclosures, showTurnPart, turnParts, type TurnPart } from './turnBlocks';

type Anchor = { id: string; fraction: number };
type Place = { anchor: Anchor | null; liveOffset?: number; tailHeight?: number };

// Search and scroll through the same passages. Markdown emphasis can split
// one hit between text nodes. A card or tree can be temporarily collapsed.
function passageNodes(row: HTMLElement) {
  const body = row.querySelector('[data-chat-content]');
  const nodes: { text: string; node?: Text; part?: TurnPart }[] = [];
  if (!body) return nodes;
  const add = (node: Node) => {
    const excluded = node.parentElement?.closest('button, textarea, dialog, [aria-hidden=true], [hidden]:not([data-turn-findable]), [data-turn-skip]');
    if (node.nodeValue && (!excluded || !body.contains(excluded)))
      nodes.push({ node: node as Text, text: node.nodeValue });
  };
  for (const child of body.childNodes) {
    if (child instanceof Text) {
      add(child);
      continue;
    }
    const parts = child instanceof HTMLElement && turnParts(child);
    if (parts) {
      for (const part of parts) nodes.push({ text: '\n' }, { part, text: part.text });
      nodes.push({ text: '\n' });
      continue;
    }
    const walker = document.createTreeWalker(child, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) add(node);
  }
  return nodes;
}

export function renderedChatText(content: HTMLElement | null) {
  const result = new Map<string, string>();
  for (const row of content?.querySelectorAll<HTMLElement>('[data-chat-row]') ?? []) {
    const nodes = passageNodes(row);
    if (nodes.length || row.querySelector('[data-chat-content]'))
      result.set(row.dataset.chatRow!, nodes.map((n) => n.text).join(''));
  }
  return result;
}

type Passage = { range?: Range; fallback?: HTMLElement; reset?: () => void };
function passageRange(row: HTMLElement, keyword: string, start?: number): Passage | undefined {
  if (!keyword) return;
  const nodes = passageNodes(row);
  const text = nodes.map((n) => n.text).join('');
  // The navigator already found the original, case-preserving text. Folding it
  // again here could change its length and move the highlight into another word.
  const from = start ?? text.indexOf(keyword);
  if (from < 0 || !text.startsWith(keyword, from)) return;
  const range = document.createRange();
  let at = 0;
  for (const { node, text, part } of nodes) {
    if (at <= from && from < at + text.length) {
      if (part) {
        const target = showTurnPart(part);
        // A hidden answer leads to its question. Only the reader can reveal it.
        if (!target.node || from + keyword.length > at + text.length) return target;
        range.setStart(target.node, from - at);
        range.setEnd(target.node, from + keyword.length - at);
        return { range, reset: target.reset };
      }
      if (!node) return;
      range.setStart(node, from - at);
    }
    if (node && from + keyword.length <= at + text.length) {
      range.setEnd(node, from + keyword.length - at);
      return { range };
    }
    at += text.length;
  }
}

// Wide code and table cells scroll independently from the transcript.
function showPassage({ range, fallback, reset }: Passage) {
  const restoreFolds = range && previewTurnDisclosures(range.startContainer);
  highlight(range);
  const left = new Map<HTMLElement, number>();
  const rect = range?.getBoundingClientRect?.() ?? fallback?.getBoundingClientRect();
  if (rect && range) {
    for (
      let el = range.startContainer.parentElement;
      el && !el.hasAttribute('data-chat-content');
      el = el.parentElement
    ) {
      if (!el.clientWidth || el.scrollWidth <= el.clientWidth) continue;
      const bounds = el.getBoundingClientRect();
      const match = range.getBoundingClientRect();
      if (match.left >= bounds.left && match.right <= bounds.right) continue;
      left.set(el, el.scrollLeft);
      el.scrollLeft += match.left - bounds.left - Math.max(0, (el.clientWidth - match.width) / 2);
    }
  }
  return {
    rect,
    undo:
      reset || restoreFolds || left.size
        ? () => {
            reset?.();
            restoreFolds?.();
            for (const [el, offset] of left) el.scrollLeft = offset;
          }
        : undefined,
  };
}

function highlight(range?: Range) {
  if (typeof CSS === 'undefined' || !CSS.highlights || typeof Highlight === 'undefined') return;
  if (range) CSS.highlights.set('anx-turn-hit', new Highlight(range));
  else CSS.highlights.delete('anx-turn-hit');
}

function read(key: string): Anchor | null {
  try {
    const item = JSON.parse(cloudState.getItem(key) ?? 'null');
    if (typeof item?.id === 'string' && Number.isFinite(item.fraction)) return item;
  } catch {}
  return null;
}

// Keep a message and a relative point inside it, not a document scroll offset.
// No message, pending selection or provider setting is serialized.
export function useChatScroll(session: string, tip: number | undefined, streaming: boolean) {
  const viewport = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const key = session ? libraryStorageKey('chat.position.' + JSON.stringify([session, tip])) : '';
  const [row, setRow] = useState<string>();
  const [previous, setPrevious] = useState<string | null>();
  const prior = useRef<Place | undefined>(undefined);
  const scope = useRef({ session, streaming });
  const navigate = useRef<(id?: string, keyword?: string, start?: number) => boolean>(() => false);
  const jump = useCallback(
    (id: string, keyword?: string, start?: number) => navigate.current(id, keyword, start),
    [],
  );
  const back = useCallback(() => navigate.current(), []);
  const anchor = useRef<Anchor | null>(null);
  const live = useRef<number | undefined>(undefined);
  const positioned = useRef(-1);
  const save = useRef<() => void>(() => {});
  const undo = useRef<(() => void) | undefined>(undefined);
  const resetPassage = useCallback(() => {
    highlight();
    undo.current?.();
    undo.current = undefined;
  }, []);
  const latest = useCallback(() => {
    resetPassage();
    anchor.current = null;
    prior.current = undefined;
    save.current();
    setRow(undefined);
    setPrevious(undefined);
    const el = viewport.current;
    if (el) {
      el.scrollTop = el.scrollHeight;
      positioned.current = el.scrollTop;
    }
  }, [resetPassage]);
  useLayoutEffect(() => {
    const el = viewport.current;
    if (!el) return;
    // A reply may acquire a permanent tip twice (question, then answer).
    // Keep an explicit jump while that same session is still being streamed.
    const continuing = scope.current.session === session && scope.current.streaming;
    if (!continuing) {
      anchor.current = key ? read(key) : null;
      live.current = undefined;
      prior.current = undefined;
      setPrevious(undefined);
    }
    setRow(anchor.current?.id);
    const rows = () => content.current?.querySelectorAll<HTMLElement>('[data-chat-row]');
    positioned.current = -1;
    let width = 0;
    let height = 0;
    // A growing response has no final height or permanent ID yet.
    const restore = () => {
      width = el.clientWidth;
      height = el.clientHeight;
      if (!height) return;
      const list = rows();
      const saved = anchor.current;
      if (!saved) {
        el.scrollTop = el.scrollHeight;
        positioned.current = el.scrollTop;
        return;
      }
      if (!list?.length) return;
      let match = Array.from(list).find((node) => node.dataset.chatRow === saved.id);
      if (!match && saved.id === 'streaming' && live.current !== undefined) {
        match = list[list.length - 1];
        anchor.current = {
          id: match.dataset.chatRow!,
          fraction: live.current / Math.max(1, match.offsetHeight),
        };
        setRow(anchor.current.id);
        save.current();
      }
      if (!match) {
        anchor.current = null;
        setRow(undefined);
        el.scrollTop = el.scrollHeight;
        positioned.current = el.scrollTop;
        return;
      }
      const rect = match.getBoundingClientRect();
      const offset =
        saved.id === 'streaming' && live.current !== undefined ? live.current : rect.height * saved.fraction;
      el.scrollTop += rect.top - el.getBoundingClientRect().top + offset;
      positioned.current = el.scrollTop;
    };
    // Only user movement can change a saved position. Closing an untouched
    // older view must never overwrite where another browser stopped.
    let pending: number | undefined;
    let lastSave = 0;
    let removed = false;
    const remember = () => {
      if (pending === undefined) return;
      window.clearTimeout(pending);
      pending = undefined;
      if (!key || removed || anchor.current?.id === 'streaming') return;
      lastSave = Date.now();
      if (anchor.current) cloudState.setItem(key, JSON.stringify(anchor.current));
      else cloudState.removeItem(key);
    };
    save.current = () => {
      if (!key || pending !== undefined || anchor.current?.id === 'streaming') return;
      pending = window.setTimeout(remember, Math.max(0, lastSave + 160 - Date.now()));
    };
    function deleted(event: Event) {
      if ((event as CustomEvent<Set<string>>).detail.has(session)) removed = true;
    }
    function external(event: Event) {
      if ((event as CustomEvent<string[]>).detail.includes(key)) {
        window.clearTimeout(pending);
        pending = undefined;
      }
    }
    const visiblePlace = (): Place | undefined => {
      const top = el.getBoundingClientRect().top;
      for (const row of rows() ?? []) {
        const rect = row.getBoundingClientRect();
        if (rect.bottom <= top || !rect.height) continue;
        const id = row.dataset.chatRow!;
        return {
          anchor: { id, fraction: (top - rect.top) / rect.height },
          liveOffset: id === 'streaming' ? top - rect.top : undefined,
        };
      }
    };
    const scroll = () => {
      // A restore queues a scroll event. Another layout may already be visible
      // by the time it fires (a mobile popup turning into a sidebar).
      if (!el.clientHeight || el.scrollTop === positioned.current) return;
      // Switching from a sidebar to a wide bottom panel can clamp scrollTop
      // to the new end before ResizeObserver runs. Keep the reader's anchor.
      if (el.clientWidth !== width || el.clientHeight !== height) {
        restore();
        return;
      }
      positioned.current = -1;
      if (el.scrollHeight - el.scrollTop - el.clientHeight < 24) {
        anchor.current = null;
        setRow(undefined);
        save.current();
        return;
      }
      const point = visiblePlace();
      if (!point?.anchor) return;
      anchor.current = point.anchor;
      live.current = point.liveOffset;
      setRow(point.anchor.id);
      save.current();
    };
    navigate.current = (id, keyword = '', start) => {
      if (id) {
        const match = Array.from(rows() ?? []).find((node) => node.dataset.chatRow === id);
        if (!match) return false;
        if (keyword && undo.current) flushSync(resetPassage);
        else resetPassage();
        // At the tail, remember the visible passage as well. If a reply grows
        // while the reader is away, Back and Latest now have different targets.
        prior.current = anchor.current
          ? { anchor: anchor.current, liveOffset: live.current }
          : { anchor: null, ...visiblePlace(), tailHeight: content.current?.offsetHeight };
        setPrevious(anchor.current?.id ?? null);
        const passage = showPassage(passageRange(match, keyword, start) ?? {});
        undo.current = passage.undo;
        const rect = passage.rect;
        const offset = rect?.height ? Math.max(0, rect.top - match.getBoundingClientRect().top - 14) : 0;
        anchor.current = { id, fraction: offset / Math.max(1, match.getBoundingClientRect().height) };
        live.current = id === 'streaming' ? offset : undefined;
      } else {
        if (undo.current) flushSync(resetPassage);
        else resetPassage();
        const point = prior.current;
        if (!point) return false;
        const unchanged =
          point.tailHeight !== undefined && point.tailHeight === content.current?.offsetHeight;
        anchor.current = unchanged ? null : point.anchor;
        live.current = point.liveOffset;
        prior.current = undefined;
        setPrevious(undefined);
      }
      setRow(anchor.current?.id);
      restore();
      save.current();
      return true;
    };
    restore();
    if (continuing && anchor.current) save.current();
    el.addEventListener('scroll', scroll);
    el.addEventListener('scrollend', remember);
    window.addEventListener('pagehide', remember);
    window.addEventListener(sessionsRemoved, deleted);
    window.addEventListener('anx:cloud-state', external);
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(restore);
    observer?.observe(el);
    if (content.current) observer?.observe(content.current);
    return () => {
      resetPassage();
      observer?.disconnect();
      el.removeEventListener('scroll', scroll);
      el.removeEventListener('scrollend', remember);
      window.removeEventListener('pagehide', remember);
      window.removeEventListener(sessionsRemoved, deleted);
      window.removeEventListener('anx:cloud-state', external);
      navigate.current = () => false;
      save.current = () => {};
      remember();
    };
  }, [key, latest, resetPassage]);
  // Explicitly starting a turn follows the answer. Scrolling up mid-stream
  // detaches the viewport until the reader returns to the bottom.
  useLayoutEffect(() => {
    scope.current = { session, streaming };
    if (streaming) latest();
  }, [session, streaming, latest]);
  return { viewport, content, row, latest: row ? latest : undefined, jump, back, previous };
}
