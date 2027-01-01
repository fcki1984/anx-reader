import { useEffect, useLayoutEffect, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { useReadingVisit } from './readingVisit';
import { cancelTurnLookup, firstAlert, useAiTurns } from '../api/aiTurns';
import type { AiTurn, CloudNote } from '../api/types';

export function useReaderTurns(bookKey: string, panel: string, notes: CloudNote[],
  openChat: () => void, openThought: (note: CloudNote) => void,
  fromChat?: { bookKey: string; sessionId?: string; answerId?: string; draftScope?: string }, fileSha256?: string | null) {
  const readingVisit = useReadingVisit(bookKey, fileSha256);
  const { turns } = useAiTurns();
  const client = useQueryClient();
  // Closing a panel or opening the TOC need not change the route.
  useLayoutEffect(() => () => cancelTurnLookup(client), [client, panel, bookKey]);
  const alert = firstAlert(turns.filter(t => t.bookKey === bookKey));
  const [focus, setFocus] = useState<AiTurn>();
  useEffect(() => {
    setFocus(turn => panel === (turn?.sessionId ? 'ai' : 'thought') ? turn : undefined);
  }, [panel]);
  // Wait for a readable page before opening the panel. Subsequent openings
  // follow the reader's selection, including any switch to a different chat.
  const [initialSession, setInitialSession] = useState<string>();
  useEffect(() => {
    if (readingVisit.opened) {
      if (panel !== 'ai') setInitialSession(undefined);
    } else if (fromChat?.bookKey === bookKey && fromChat.sessionId !== undefined) {
      readingVisit.opened = true;
      readingVisit.sessionId = fromChat.sessionId;
      readingVisit.viewedAnswer = fromChat.answerId;
      if (!fromChat.sessionId && fromChat.draftScope)
        readingVisit.draftScope = fromChat.draftScope;
      setInitialSession(fromChat.sessionId);
      openChat();
    }
  }, [bookKey, fromChat, panel, readingVisit]);
  function open(turn: AiTurn) {
    if (turn.bookKey !== bookKey) return false;
    if (turn.sessionId) openChat();
    else {
      const note = notes.find(n => n.thoughtId === turn.thoughtId && !n.isDeleted && n.cfi === turn.cfi);
      if (!note) return false;
      openThought(note);
    }
    setFocus({ ...turn });
    return true;
  }
  useEffect(() => {
    const handle = (event: Event) => {
      const turn = (event as CustomEvent<AiTurn>).detail;
      if (open(turn)) event.preventDefault();
    };
    window.addEventListener('anx:reader-turn', handle);
    return () => window.removeEventListener('anx:reader-turn', handle);
  });
  return { alert, focus, initialSession, readingVisit };
}
