import { useId, type SelectHTMLAttributes } from 'react';
import { ChevronDown } from 'lucide-react';

// Retain the browser's native picker, keyboard navigation and touch sheet.
// Its options describe the policy. The closed field shows the actual target.
export function ResolvedSelect({
  display,
  className = '',
  children,
  ...props
}: SelectHTMLAttributes<HTMLSelectElement> & { display: string; 'data-testid'?: string }) {
  const name = useId();
  return (
    <span
      className={
        'relative flex min-w-0 items-center gap-1 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] px-2 focus-within:outline-2 focus-within:outline-[var(--anx-primary)] has-[select:disabled]:opacity-70 ' +
        className
      }
    >
      <span className="truncate" id={name} data-resolved-choice="">
        {display}
      </span>
      <ChevronDown size={14} className="ml-auto shrink-0" aria-hidden />
      <select
        {...props}
        title={props.title || display}
        aria-describedby={name}
        className="absolute inset-0 h-full w-full cursor-pointer opacity-0 disabled:cursor-default"
      >
        {children}
      </select>
    </span>
  );
}
