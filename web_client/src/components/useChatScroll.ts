import { sessionsRemoved } from '../api/sessionChoice';
import { cloudState } from '../api/cloudState';
import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import { libraryStorageKey } from '../api/client';

type Anchor = { id: string; fraction: number };
type Place = { anchor: Anchor | null; liveOffset?: number; tailHeight?: number };

// Align a long answer to the matching passage when the Markdown renderer
// exposes the term in a text node. A split or hidden token falls back to the row.
function passageOffset(row: HTMLElement, keyword: string) {
  const body = row.querySelector('[data-chat-bubble] > div');
  if (!keyword || !body) return 0;
  const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const start = node.nodeValue?.toLowerCase().indexOf(keyword) ?? -1;
    if (start < 0) continue;
    const range = document.createRange();
    range.setStart(node, Math.min(start, node.nodeValue!.length));
    range.setEnd(node, Math.min(start + keyword.length, node.nodeValue!.length));
    const rect = range.getBoundingClientRect?.();
    if (rect?.height) return Math.max(0, rect.top - row.getBoundingClientRect().top - 14);
  }
  return 0;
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
  const navigate = useRef<(id?: string, keyword?: string) => boolean>(() => false);
  const jump = useCallback((id: string, keyword?: string) => navigate.current(id, keyword), []);
  const back = useCallback(() => navigate.current(), []);
  const anchor = useRef<Anchor | null>(null);
  const live = useRef<number | undefined>(undefined);
  const positioned = useRef(-1);
  const save = useRef<() => void>(() => {});
  const latest = useCallback(() => {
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
  }, []);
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
    navigate.current = (id, keyword = '') => {
      if (id) {
        const match = Array.from(rows() ?? []).find((node) => node.dataset.chatRow === id);
        if (!match) return false;
        const offset = passageOffset(match, keyword);
        // At the tail, remember the visible passage as well. If a reply grows
        // while the reader is away, Back and Latest now have different targets.
        prior.current = anchor.current
          ? { anchor: anchor.current, liveOffset: live.current }
          : { anchor: null, ...visiblePlace(), tailHeight: content.current?.offsetHeight };
        setPrevious(anchor.current?.id ?? null);
        anchor.current = { id, fraction: offset / Math.max(1, match.getBoundingClientRect().height) };
        live.current = id === 'streaming' ? offset : undefined;
      } else {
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
  }, [key, latest]);
  // Explicitly starting a turn follows the answer. Scrolling up mid-stream
  // detaches the viewport until the reader returns to the bottom.
  useLayoutEffect(() => {
    scope.current = { session, streaming };
    if (streaming) latest();
  }, [session, streaming, latest]);
  return { viewport, content, row, latest: row ? latest : undefined, jump, back, previous };
}
