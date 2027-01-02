import { createContext } from 'react';

// Shared by saved replies, the live transcript and quoted material. Keep the
// three Markdown choices independent of one another and of the input editor.
export const defaultFormat = {
  markdownUser: true,
  markdownAnswer: true,
  markdownPreview: true,
  expandDetails: false,
  foldSteps: false,
  foldCode: false,
  highlightCode: true,
  wrapCode: true,
};
export type ChatFormat = typeof defaultFormat;
export const ChatFormatContext = createContext<ChatFormat | undefined>(undefined);
