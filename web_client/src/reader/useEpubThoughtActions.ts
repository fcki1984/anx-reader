import type { ComponentProps } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudNote } from '../api/types';
import type { ThoughtThreadPanel } from './ThoughtThreadPanel';

type Actions = Required<
  Pick<
    ComponentProps<typeof ThoughtThreadPanel>,
    'onRecolorMark' | 'onUpdateThought' | 'onDeleteThought' | 'onResolveConflict'
  >
>;

export function useEpubThoughtActions(bookKey: string, notes: CloudNote[]): Actions {
  const queryClient = useQueryClient();
  return {
    onRecolorMark: async (note, color) => {
      const { type, cfi, content, chapter } = note;
      // The note key selected by the reader wins even if old imports duplicated a CFI.
      await api.createNote(bookKey, { type, cfi, content, chapter, color }, [note]);
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    },
    onUpdateThought: async (noteKey, readerNote, serverSeq, referenceJson) => {
      const previous = notes.find((n) => n.noteKey === noteKey);
      await api.updateNote(
        noteKey,
        {
          bookKey,
          referenceJson,
          readerNote: (previous?.readerNote ?? '') === readerNote ? undefined : readerNote,
        },
        serverSeq,
        notes,
      );
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    },
    onDeleteThought: async (noteKey, serverSeq) => {
      await api.deleteNote(noteKey, serverSeq, notes);
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    },
    onResolveConflict: async (noteKey, text, serverSeq) => {
      try {
        await api.resolveNoteConflict(
          noteKey,
          text === null ? { delete: true, serverSeq } : { readerNote: text, serverSeq },
        );
      } catch {
        window.alert('未能处理冲突，请检查网络和最新回复。有跟帖时请先保留文字版本。');
      }
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    },
  };
}
