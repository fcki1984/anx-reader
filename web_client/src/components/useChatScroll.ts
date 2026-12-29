import { sessionsRemoved } from '../api/sessionChoice';
import { cloudState } from '../api/cloudState';
import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import { libraryStorageKey } from '../api/client';

type Anchor = { id: string; fraction: number };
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
  const [away, setAway] = useState(false);
  const anchor = useRef<Anchor | null>(null);
  const positioned = useRef(-1);
  const save = useRef<() => void>(() => {});
  const latest = useCallback(() => {
    anchor.current = null;
    save.current();
    setAway(false);
    const el = viewport.current;
    if (el) {
      el.scrollTop = el.scrollHeight;
      positioned.current = el.scrollTop;
    }
  }, []);
  useLayoutEffect(() => {
    const el = viewport.current;
    if (!el) return;
    anchor.current = key ? read(key) : null;
    setAway(!!anchor.current);
    const rows = () => content.current?.querySelectorAll<HTMLElement>('[data-chat-row]');
    positioned.current = -1;
    let width = 0;
    let height = 0;
    // A growing response has no final height or permanent ID yet.
    let liveOffset: number | undefined;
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
      if (!match && saved.id === 'streaming' && liveOffset !== undefined) {
        match = list[list.length - 1];
        anchor.current = {
          id: match.dataset.chatRow!,
          fraction: liveOffset / Math.max(1, match.offsetHeight),
        };
      }
      if (!match) {
        anchor.current = null;
        setAway(false);
        el.scrollTop = el.scrollHeight;
        positioned.current = el.scrollTop;
        return;
      }
      const rect = match.getBoundingClientRect();
      const offset =
        saved.id === 'streaming' && liveOffset !== undefined ? liveOffset : rect.height * saved.fraction;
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
        setAway(false);
        save.current();
        return;
      }
      const top = el.getBoundingClientRect().top;
      const list = rows();
      if (!list) return;
      for (const row of list) {
        const rect = row.getBoundingClientRect();
        if (rect.bottom <= top || !rect.height) continue;
        anchor.current = { id: row.dataset.chatRow!, fraction: (top - rect.top) / rect.height };
        liveOffset = anchor.current.id === 'streaming' ? top - rect.top : undefined;
        setAway(true);
        save.current();
        return;
      }
    };
    restore();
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
      save.current = () => {};
      remember();
    };
  }, [key, latest]);
  // Explicitly starting a turn follows the answer. Scrolling up mid-stream
  // detaches the viewport until the reader returns to the bottom.
  useLayoutEffect(() => {
    if (streaming) latest();
  }, [streaming, latest]);
  return { viewport, content, latest: away ? latest : undefined };
}
