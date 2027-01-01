import type { AiChatMessage, ReadingOrigin } from './types';

// A position from a different edition may point at unrelated text.
export function originalLocation(
  question: AiChatMessage,
  bookKey: string | null | undefined,
  fileSha256: string | null | undefined,
): ReadingOrigin | undefined {
  const origin = question.readingOrigin;
  if (bookKey && fileSha256 && origin?.bookKey === bookKey && origin.fileSha256 === fileSha256) {
    return origin;
  }
}
