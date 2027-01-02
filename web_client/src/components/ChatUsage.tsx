import { Info } from 'lucide-react';
import { useId, useLayoutEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import type { AiChatMessage, RequestUsage } from '../api/types';

const metrics = [
  ['input_tokens', 'inputTokens'],
  ['output_tokens', 'outputTokens'],
  ['total_tokens', 'totalTokens'],
  ['cached_tokens', 'cacheReadTokens'],
  ['reasoning_tokens', 'reasoningTokens'],
] as const;
const formatCount = new Intl.NumberFormat('en-US');
const isCount = (value: unknown): value is number =>
  typeof value === 'number' && Number.isSafeInteger(value) && value >= 0;

// The server aggregates all main-model calls, including tool continuations.
// Do not fill an unreported counter with a first/last-call value or a guess.
function metric(usage: AiChatMessage['usage'], field: keyof RequestUsage) {
  const count = usage?.[field];
  if (!isCount(count)) return '—';
  if (field === 'cacheReadTokens' && isCount(usage?.inputTokens) && count > usage.inputTokens) return '—';
  if (field === 'reasoningTokens' && isCount(usage?.outputTokens) && count > usage.outputTokens) return '—';
  return formatCount.format(count);
}

export function ReplyTiming({ usage }: Pick<AiChatMessage, 'usage'>) {
  const { firstTokenMs, elapsedMs } = usage ?? {};
  if (!isCount(firstTokenMs) && !isCount(elapsedMs)) return null;
  const seconds = (value: number) => +(value / 1000).toFixed(2) + ' 秒';
  return <div className="anx-reply-timing">
    {isCount(firstTokenMs) && <span>首字 {seconds(firstTokenMs)}</span>}
    {isCount(elapsedMs) && <span>用时 {seconds(elapsedMs)}</span>}
  </div>;
}

export function ChatUsage({ usage }: Pick<AiChatMessage, 'usage'>) {
  const id = useId();
  const button = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const [mode, show] = useState<'hover' | 'pinned'>();
  const open = !!mode;
  useLayoutEffect(() => {
    if (!open) return;
    const anchor = button.current!;
    const popup = panel.current!;
    const viewport = window.visualViewport;
    const position = () => {
      const bounds = anchor.getBoundingClientRect();
      const left = viewport?.offsetLeft ?? 0;
      const top = viewport?.offsetTop ?? 0;
      const width = viewport?.width ?? window.innerWidth;
      const height = viewport?.height ?? window.innerHeight;
      const available = anchor.closest('[data-chat-scroll]')?.getBoundingClientRect();
      if (available && available.height > 0 && (bounds.bottom <= available.top || bounds.top >= available.bottom)) {
        show(undefined);
        return;
      }
      popup.style.maxWidth = Math.max(1, width - 16) + 'px';
      popup.style.maxHeight = Math.max(1, height - 16) + 'px';
      const box = popup.getBoundingClientRect();
      const above = bounds.top - box.height - 6;
      popup.style.left = Math.max(left + 8, Math.min(bounds.left - 34, left + width - box.width - 8)) + 'px';
      popup.style.top = Math.max(top + 8, Math.min(above >= top + 8 ? above : bounds.bottom + 6,
        top + height - box.height - 8)) + 'px';
    };
    const closeOutside = (event: Event) => {
      if (!anchor.contains(event.target as Node) && !popup.contains(event.target as Node)) show(undefined);
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !event.isComposing) {
        event.preventDefault();
        event.stopPropagation();
        show(undefined);
      }
    };
    position();
    document.addEventListener('keydown', escape, true);
    document.addEventListener('pointerdown', closeOutside, true);
    document.addEventListener('focusin', closeOutside);
    window.addEventListener('resize', position);
    window.addEventListener('scroll', position, true);
    viewport?.addEventListener('resize', position);
    viewport?.addEventListener('scroll', position);
    return () => {
      document.removeEventListener('keydown', escape, true);
      document.removeEventListener('pointerdown', closeOutside, true);
      document.removeEventListener('focusin', closeOutside);
      window.removeEventListener('resize', position);
      window.removeEventListener('scroll', position, true);
      viewport?.removeEventListener('resize', position);
      viewport?.removeEventListener('scroll', position);
    };
  }, [open]);
  return <>
    <button ref={button} className="anx-reply-info" type="button" aria-label="整条回答用量"
      aria-expanded={open} aria-controls={open ? id : undefined}
      onPointerEnter={e => { if (e.pointerType === 'mouse') show(old => old ?? 'hover'); }}
      onPointerLeave={() => show(old => old === 'hover' ? undefined : old)}
      onClick={() => show(old => old === 'pinned' ? undefined : 'pinned')}>
      <Info size={16} aria-hidden />
    </button>
    {open && createPortal(
      <div id={id} ref={panel} role="group" aria-label="整条回答的用量" className="anx-reply-usage">
        {metrics.map(([label, field]) => (
          <div key={field}><span>{label}:</span><span>{metric(usage, field)}</span></div>
        ))}
      </div>,
      document.body,
    )}
  </>;
}
