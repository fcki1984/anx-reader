import type { RefObject } from 'react';
import type { ThreadRow } from '../api/threads';

// Only scroll the list owning the reply. The book, surrounding dialogs and
// the parallel reading pane may have independent scroll positions.
export function focusReply(list: HTMLElement, noteKey: string) {
  const item = Array.from(list.querySelectorAll<HTMLElement>('[data-thread-note]')).find(
    (el) => el.dataset.threadNote === noteKey,
  );
  if (!item) return;
  item.focus({ preventScroll: true });
  const here = item.getBoundingClientRect(),
    view = list.getBoundingClientRect();
  list.scrollTop += here.top - view.top - Math.max(0, (view.height - here.height) / 2);
}

export function ReplyTarget({
  list,
  target,
}: {
  list: RefObject<HTMLElement | null>;
  target: NonNullable<ThreadRow['target']>;
}) {
  return (
    <button
      type="button"
      className="min-h-8 rounded-md px-1.5 text-xs text-[var(--anx-primary)] hover:underline"
      onClick={() => list.current && focusReply(list.current, target.noteKey)}
    >
      回复 {target.number}
    </button>
  );
}
