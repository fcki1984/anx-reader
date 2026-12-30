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

export function useThoughtActions(bookKey: string, notes: CloudNote[], fileSha256?: string): Actions {
  const queryClient = useQueryClient();
  return {
    onRecolorMark: async (note, color) => {
      const { type, cfi, content, chapter } = note;
      // The note key selected by the reader wins even if old imports duplicated a CFI.
      await api.createNote(bookKey, { type, cfi, content, chapter, color, fileSha256 }, [note]);
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    },
    onUpdateThought: async (noteKey, readerNote, serverSeq, referenceJson) => {
      const previous = notes.find((n) => n.noteKey === noteKey);
      await api.updateNote(
        noteKey,
        {
          bookKey,
          fileSha256,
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
          text === null ? { delete: true, serverSeq, fileSha256 } : { readerNote: text, serverSeq, fileSha256 },
        );
      } finally {
        void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
        void queryClient.invalidateQueries({ queryKey: ['books'] });
      }
    },
  };
}
