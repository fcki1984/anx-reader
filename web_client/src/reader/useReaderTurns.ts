import { useEffect, useRef, useState } from 'react';
import { firstAlert, useAiTurns } from '../api/aiTurns';
import type { AiTurn, CloudNote } from '../api/types';

export function useReaderTurns(bookKey: string, panel: string, notes: CloudNote[],
  openChat: () => void, openThought: (note: CloudNote) => void,
  fromChat?: { bookKey: string; sessionId?: string }) {
  const { turns } = useAiTurns();
  const alert = firstAlert(turns.filter(t => t.bookKey === bookKey));
  const [focus, setFocus] = useState<AiTurn>();
  useEffect(() => {
    if (panel !== 'ai' && panel !== 'thought') setFocus(undefined);
  }, [panel]);
  // Wait for a readable page before opening the panel. Subsequent openings
  // follow the reader's selection, including any switch to a different chat.
  const opened = useRef(false);
  const [initialSession, setInitialSession] = useState<string>();
  useEffect(() => {
    if (opened.current) {
      if (panel !== 'ai') setInitialSession(undefined);
    } else if (fromChat?.bookKey === bookKey && fromChat.sessionId !== undefined) {
      opened.current = true;
      setInitialSession(fromChat.sessionId);
      openChat();
    }
  }, [bookKey, fromChat, panel]);
  function open(turn: AiTurn) {
    if (turn.bookKey !== bookKey) return false;
    if (turn.sessionId) openChat();
    else {
      const note = notes.find(n => n.thoughtId === turn.thoughtId && !n.isDeleted && n.cfi === turn.cfi);
      if (!note) return false;
      openThought(note);
    }
    setFocus(turn);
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
  return { alert, focus, initialSession };
}
