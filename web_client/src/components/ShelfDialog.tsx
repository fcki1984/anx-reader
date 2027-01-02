import { useEffect, useRef, type ReactNode } from 'react';
import { X } from 'lucide-react';

export const pill =
  'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full border border-[var(--anx-outline-variant)] bg-[var(--anx-surface-container)] px-3 text-[13px] disabled:opacity-50';
export const primary =
  'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full bg-[var(--anx-primary)] px-4 text-sm text-[var(--anx-on-primary)] disabled:opacity-50';
export const choice = (active: boolean) =>
  active
    ? 'inline-flex min-h-10 items-center justify-center gap-1.5 rounded-full bg-[var(--anx-primary-container)] px-3 text-[13px] font-medium text-[var(--anx-on-primary-container)]'
    : pill;
export function ShelfDialog({
  title,
  close,
  children,
  busy = false,
}: {
  title: string;
  close: () => void;
  children: ReactNode;
  busy?: boolean;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      aria-label={title}
      onCancel={(e) => {
        // React delivers a nested dialog's cancel to its ancestors as well.
        // Esc in a conflict review must leave the share card and its draft open.
        if (e.target !== e.currentTarget) return;
        e.preventDefault();
        e.stopPropagation();
        if (!busy) close();
      }}
      className="anx-panel m-auto max-h-[92dvh] w-[min(94vw,34rem)] overflow-y-auto p-4 text-sm shadow-xl backdrop:bg-black/40"
    >
      <header className="mb-3 flex items-center justify-between">
        <h2 className="min-w-0 text-lg font-semibold [overflow-wrap:anywhere]">{title}</h2>
        <button type="button" disabled={busy} onClick={close} className="p-2" aria-label="关闭">
          <X size={20} />
        </button>
      </header>
      {children}
    </dialog>
  );
}
