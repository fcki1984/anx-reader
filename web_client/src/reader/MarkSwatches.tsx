import { markColors } from './useReadingMarks';

export function MarkSwatches({
  color,
  label,
  onPick,
}: {
  color: string;
  label: string;
  onPick: (color: string) => void;
}) {
  const active = color.replace(/^#/, '').toUpperCase();
  return markColors(active).map((c) => (
    <button
      key={c.hex}
      type="button"
      title={label + ' · ' + c.label}
      aria-label={label + ' · ' + c.label}
      aria-pressed={active === c.hex}
      className="grid size-12 shrink-0 place-items-center rounded-xl hover:bg-[var(--anx-surface)]"
      onClick={() => onPick(c.hex)}
    >
      <span
        className="size-6 rounded-full border border-black/15"
        style={{
          backgroundColor: '#' + c.hex,
          outline: active === c.hex ? '2px solid currentColor' : undefined,
          outlineOffset: 3,
        }}
      />
    </button>
  ));
}
