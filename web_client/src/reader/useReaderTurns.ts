import { useEffect, useState } from 'react';
import { firstAlert, useAiTurns } from '../api/aiTurns';
import type { AiTurn, CloudNote } from '../api/types';

export function useReaderTurns(bookKey: string, panel: string, notes: CloudNote[],
  openChat: () => void, openThought: (note: CloudNote) => void) {
  const { turns } = useAiTurns();
  const alert = firstAlert(turns.filter(t => t.bookKey === bookKey));
  const [focus, setFocus] = useState<AiTurn>();
  useEffect(() => {
    if (panel !== 'ai' && panel !== 'thought') setFocus(undefined);
  }, [panel]);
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
  return { alert, focus };
}
