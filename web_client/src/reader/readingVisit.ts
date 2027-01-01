import { createContext, useContext, useLayoutEffect, useMemo, useRef } from 'react';
import { useLocation, useMatch } from 'react-router-dom';
import type { AuthMe } from '../api/types';

export type ReadingVisit = {
  opened?: boolean;
  sessionId?: string;
  // A new conversation exists only after the server accepts its first turn.
  pending?: Promise<void>;
  dispatchedId?: string;
  viewedAnswer?: string;
  draftScope?: string;
};

type VisitSlot = { edition?: string; visit?: ReadingVisit; targetRead?: boolean };
export const ReadingVisitContext = createContext<VisitSlot | undefined>(undefined);

// The reader unmounts while the cloud connection is paused. Retain the
// choice in this tab, for this visit only, including a trip to chat settings.
export function useReadingSlot(me: AuthMe | null | undefined, changed: boolean) {
  const match = useMatch('/read/:bookKey');
  const { pathname, key, state } = useLocation();
  const committed = useRef<{ owner: string; book: string; key: string; value: VisitSlot } | undefined>(undefined);
  const book = match?.params.bookKey;
  const owner = me && JSON.stringify([me.libraryId, me.generation, me.deviceId]);
  // React may start a navigation and then abandon it. Only a committed
  // change can retire the active reader's conversation and pending receipt.
  const previous = committed.current;
  const visiting = (pathname === '/settings' || (pathname === '/ai' && state?.chatHit)) &&
    state?.chatReturn && state.chatReturn === previous?.key;
  let next = previous;
  if (changed || me === null || (!book && !visiting) || (owner && previous?.owner !== owner))
    next = undefined;
  if (book && owner && !changed) {
    // Reconnecting reuses this entry. Opening a new link, even the same URL,
    // can target the same book again without forgetting the current chat.
    const value = next?.book === book ? next.value : {};
    next = { owner, book, key, value: next?.key === key ? value : { ...value, targetRead: false } };
  }
  useLayoutEffect(() => { committed.current = next; });
  return next?.value;
}

// Keep the link stable during this opening, including retries. Once a page
// was readable, a remount after a network interruption uses cloud progress.
export function useOpeningTarget(target: string | null) {
  const slot = useContext(ReadingVisitContext);
  return useMemo(() => slot?.targetRead ? null : target, [slot, target]);
}

export function useReadingVisit(bookKey: string, fileSha256?: string | null): ReadingVisit {
  const host = useContext(ReadingVisitContext);
  const local = useMemo<VisitSlot>(() => ({}), []);
  const slot = host ?? local;
  const edition = JSON.stringify([bookKey, fileSha256]);
  const visit = slot.edition === edition && slot.visit ? slot.visit : {};
  useLayoutEffect(() => {
    slot.edition = edition;
    slot.visit = visit;
  }, [slot, edition, visit]);
  return visit;
}
