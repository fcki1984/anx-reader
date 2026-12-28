import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import { libraryStorageKey } from '../api/client';

type Anchor = { id: string; fraction: number };
function read(key: string): Anchor | null {
  try {
    const item = JSON.parse(sessionStorage.getItem(key) ?? 'null');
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
  const latest = useCallback(() => {
    anchor.current = null;
    setAway(false);
    const el = viewport.current;
    if (el) el.scrollTop = el.scrollHeight;
  }, []);
  useLayoutEffect(() => {
    const el = viewport.current;
    if (!el) return;
    anchor.current = key ? read(key) : null;
    setAway(!!anchor.current);
    const rows = () => content.current?.querySelectorAll<HTMLElement>('[data-chat-row]');
    let positioned = -1;
    let width = 0;
    let height = 0;
    // A growing response has no final height or permanent ID yet.
    let liveOffset: number | undefined;
    const restore = () => {
      if (!el.clientHeight) return;
      width = el.clientWidth;
      height = el.clientHeight;
      const list = rows();
      const saved = anchor.current;
      if (!saved) {
        el.scrollTop = el.scrollHeight;
        positioned = el.scrollTop;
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
        latest();
        return;
      }
      const rect = match.getBoundingClientRect();
      const offset =
        saved.id === 'streaming' && liveOffset !== undefined ? liveOffset : rect.height * saved.fraction;
      el.scrollTop += rect.top - el.getBoundingClientRect().top + offset;
      positioned = el.scrollTop;
    };
    const remember = () => {
      if (!key) return;
      try {
        if (anchor.current && anchor.current.id !== 'streaming')
          sessionStorage.setItem(key, JSON.stringify(anchor.current));
        else sessionStorage.removeItem(key);
      } catch {}
    };
    const scroll = () => {
      // A restore queues a scroll event. Another layout may already be visible
      // by the time it fires (a mobile popup turning into a sidebar).
      if (!el.clientHeight || el.scrollTop === positioned) return;
      // Switching from a sidebar to a wide bottom panel can clamp scrollTop
      // to the new end before ResizeObserver runs. Keep the reader's anchor.
      if (el.clientWidth !== width || el.clientHeight !== height) {
        restore();
        return;
      }
      positioned = -1;
      if (el.scrollHeight - el.scrollTop - el.clientHeight < 24) {
        anchor.current = null;
        setAway(false);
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
        return;
      }
    };
    restore();
    el.addEventListener('scroll', scroll);
    window.addEventListener('pagehide', remember);
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(restore);
    observer?.observe(el);
    if (content.current) observer?.observe(content.current);
    return () => {
      observer?.disconnect();
      el.removeEventListener('scroll', scroll);
      window.removeEventListener('pagehide', remember);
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
