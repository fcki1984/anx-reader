import { useEffect, useRef, type ReactNode } from 'react';
import { X } from 'lucide-react';
import { useReaderTouch } from './useReaderTouch';

export function ReferenceDialog({
  title,
  children,
  onClose,
  guardReaderTouch = false,
  ownHeading = false,
}: {
  title: string;
  children: ReactNode;
  onClose: () => void;
  guardReaderTouch?: boolean;
  ownHeading?: boolean;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const { held, release } = useReaderTouch(guardReaderTouch);
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      aria-label={title}
      onCancel={(event) => {
        // React forwards a nested dialog's cancel even when the native
        // event does not bubble. Only dismiss the topmost dialog.
        if (event.target !== event.currentTarget) return;
        event.stopPropagation();
        if (!held.current) return onClose();
        // Keep the native dialog in the top layer so neither book receives
        // the end of the edge gesture that dismissed its table of contents.
        event.preventDefault();
        release.current = (end) => {
          if (end.cancelable) end.preventDefault();
          onClose();
        };
      }}
      className="m-auto flex max-h-[85dvh] w-[min(94vw,32rem)] flex-col rounded-2xl bg-[var(--anx-surface)] p-4 text-sm text-[var(--anx-on-surface)] shadow-xl backdrop:bg-black/35"
    >
      {!ownHeading && <div className="flex items-center justify-between">
        <h3 className="text-base font-semibold">{title}</h3>
        <button
          type="button"
          className="grid size-10 place-items-center rounded-full hover:bg-black/5"
          aria-label={'关闭' + title}
          onClick={onClose}
        >
          <X size={18} />
        </button>
      </div>}
      {children}
    </dialog>
  );
}
