import { Highlighter, Underline, type LucideIcon } from 'lucide-react';
import { MarkSwatches } from './MarkSwatches';
import type { useReadingMarks } from './useReadingMarks';

export function selectionActions(labels = true) {
  return (
    Icon: LucideIcon,
    label: string,
    click: () => void,
    active?: boolean,
    disabled = false,
    testId?: string,
    caption = label,
  ) => (
    <button
      type="button"
      aria-label={label}
      title={label}
      aria-pressed={active}
      disabled={disabled}
      onClick={click}
      data-testid={testId}
      className="flex min-h-12 min-w-12 flex-1 flex-col items-center justify-center gap-1 rounded-xl px-0.5 py-1.5 text-[13px] leading-4 hover:bg-[var(--anx-primary-container)] hover:text-[var(--anx-on-primary-container)] disabled:opacity-40 aria-pressed:bg-[var(--anx-primary)] aria-pressed:text-[var(--anx-on-primary)]"
    >
      <Icon aria-hidden size={20} />
      {labels && <span className="whitespace-nowrap">{caption}</span>}
    </button>
  );
}

export function SelectionPalette({
  marks,
  labels,
  reference,
  save,
}: {
  marks: ReturnType<typeof useReadingMarks>;
  labels?: boolean;
  reference?: boolean;
  save: (color: string) => void;
}) {
  const item = selectionActions(labels);
  const markTitle = marks.markType === 'highlight' ? '高亮' : '划线';
  return (
    <div className="flex flex-1 flex-wrap items-center justify-center">
      <div>
        {item(
          marks.markType === 'highlight' ? Highlighter : Underline,
          reference ? '切换参考标注方式' : '切换标注方式',
          () => marks.setMarkType(marks.markType === 'highlight' ? 'underline' : 'highlight'),
          undefined,
          false,
          undefined,
          markTitle,
        )}
      </div>
      <MarkSwatches color={marks.color} label={(reference ? '参考' : '') + markTitle} onPick={save} />
    </div>
  );
}
