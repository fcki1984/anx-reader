import { useLayoutEffect, useRef } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from './client';
import { isCloudBound } from './cloudState';
import {
  markDispatched, pausedDrafts, recoverableParts, releasePausedDraft, wasDispatched, watchComposer,
  type useConversationParts,
} from './chatDraftParts';
import type { usePdfOriginal } from './pdfOriginal';
import type { useSessionTurns } from '../components/BackgroundReply';
import type { ToolPermissions } from '../components/ToolPermissions';

// A temporary disconnect unmounts the entire application. Recover only the
// private parts of the same draft, once the new visit has loaded its owner,
// text, transcript, destination and current permissions. Never replay a POST.
export function useChatRecovery(
  parts: ReturnType<typeof useConversationParts>, draft: string,
  pdf: ReturnType<typeof usePdfOriginal>, { options, setOptions }: ToolPermissions,
  turns: ReturnType<typeof useSessionTurns>, target: string | undefined, ready: boolean,
) {
  const { slot, book, edition, branch, leaf, draftScope, privateDraft } = parts;
  const resend = useRef<{ scope: string; id: string } | undefined>(undefined);
  const { otherBooks } = options;
  const candidates = pausedDrafts(slot);
  const sameDraft = (item: typeof candidates[number]) => !!target && item.target === target &&
    item.book === book && item.edition === edition && item.text === draft;
  const receiptFor = (id?: string) => id ? turns.turns.find(turn => turn.submissionId === id &&
    turn.sessionId === turns.session?.id) : undefined;
  // A retry can still be running when the editor is remounted. Let the
  // transcript watcher recognize its completion as our own branch change.
  const recoveredAnswer = receiptFor(candidates.find(item => item.resend && sameDraft(item))?.resend)?.messageId;
  const checkBooks = candidates.some(item => item.otherBooks?.length);
  const books = useQuery({
    queryKey: ['books', 'lookup'], queryFn: () => api.listBooks(),
    enabled: checkBooks && ready, retry: false,
  });

  useLayoutEffect(() => {
    if (!ready || !isCloudBound() || (book && !edition)) return;
    const savedAnswer = receiptFor(resend.current?.id)?.messageId;
    if (resend.current?.scope !== draftScope || (savedAnswer && savedAnswer === leaf)) resend.current = undefined;
    const origin = target ? { book, edition, branch, leaf, target } : undefined;
    parts.rememberOrigin(origin);
    if (!origin) return;
    parts.recoverCopies(origin);
    return watchComposer(() => {
      if (!parts.current()) return;
      const value = parts.currentEntry() ? recoverableParts(privateDraft) : undefined;
      const page = !pdf?.issue && !wasDispatched(pdf?.choice) ? pdf?.page : undefined;
      const extra = !wasDispatched(otherBooks) ? otherBooks : undefined;
      if (!value && !page && !extra?.length) return;
      return { ...origin, slot, text: draft, value, page, otherBooks: extra, resend: resend.current?.id };
    });
  });

  useLayoutEffect(() => {
    if (!ready || !isCloudBound() || !parts.current()) return;
    for (const saved of candidates) {
      if (!sameDraft(saved) || privateDraft || pdf?.page || otherBooks?.length) {
        releasePausedDraft(saved);
        continue;
      }
      const samePoint = saved.branch === branch && saved.leaf === leaf;
      if (saved.resend) {
        if (!turns.query.isSuccess || turns.query.isFetching) continue;
        const receipt = receiptFor(saved.resend);
        if (receipt?.status === 'running') continue;
        // A re-answer can create a sibling, an edit a new question. Only
        // this tab's original submission can transfer the draft to either.
        const ownsBranch = !!receipt && ((!!receipt.messageId &&
          (receipt.messageId === leaf || receipt.messageId === branch)) ||
          (!!branch && receipt.questionId === branch));
        if (!ownsBranch && receipt?.messageId &&
            !turns.session?.messages.some(message => message.id === receipt.messageId)) continue;
        if (!ownsBranch && (!samePoint || receipt?.messageId)) {
          releasePausedDraft(saved);
          continue;
        }
      } else if (!samePoint) {
        releasePausedDraft(saved);
        continue;
      }
      if (saved.otherBooks?.length && books.isFetching) continue;
      if (!releasePausedDraft(saved)) continue;
      if (saved.value) parts.update(saved.value);
      if (saved.page) pdf?.attach(saved.page);
      if (saved.otherBooks?.length && books.isSuccess && (options.searchBook || options.searchNotes)) {
        const available = books.data?.books ?? [];
        const valid = saved.otherBooks.filter(item => available.some(b => b.bookKey === item.bookKey &&
          b.fileSha256 === item.fileSha256 && !b.isDeleted && b.hasFile !== false));
        if (valid.length) setOptions(previous => ({ ...previous, otherBooks: valid }));
      }
      break;
    }
  });

  function recordDispatch(submissionId: string, retry: boolean) {
    if (!parts.current()) return;
    if (retry) {
      resend.current = { scope: draftScope, id: submissionId };
      return;
    }
    resend.current = undefined;
    // The server can accept a question before the first SSE event. Keep
    // these exact objects out of recovery even if its acknowledgement is lost.
    return markDispatched(privateDraft, privateDraft?.quote, pdf?.choice, otherBooks);
  }
  return { recordDispatch, recoveredAnswer };
}
