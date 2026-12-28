import { useLayoutEffect, useRef, useState, type PointerEvent, type ReactNode } from 'react';
import { ArrowDown, MoreHorizontal, Plus } from 'lucide-react';
import './chat-menu.css';

export function ChatMenu({
  label,
  icon,
  children,
  up = true,
  onOpen,
  className = '',
  pressed,
  showLabel = false,
}: {
  label: string;
  icon: ReactNode;
  children: ReactNode;
  up?: boolean;
  onOpen?: (open: boolean) => void;
  className?: string;
  pressed?: boolean;
  showLabel?: boolean;
}) {
  const ref = useRef<HTMLDetailsElement>(null);
  const [open, setOpen] = useState(false);
  useLayoutEffect(() => {
    if (!open) return;
    const element = ref.current!;
    const summary = element.querySelector('summary')!;
    const panel = summary.nextElementSibling as HTMLElement;
    document.querySelectorAll('details.anx-chat-menu[open]').forEach((el) => {
      if (element !== el) el.removeAttribute('open');
    });
    const position = () => {
      const bounds = summary.getBoundingClientRect();
      const width = Math.min(352, window.innerWidth - 24);
      const above = up ? bounds.top > 180 : bounds.bottom + 180 > window.innerHeight;
      const space = above ? bounds.top : window.innerHeight - bounds.bottom;
      Object.assign(panel.style, {
        width: width + 'px',
        left: Math.max(12, Math.min(window.innerWidth - width - 12, bounds.left)) + 'px',
        top: above ? 'auto' : bounds.bottom + 6 + 'px',
        bottom: above ? window.innerHeight - bounds.top + 6 + 'px' : 'auto',
        maxHeight: Math.max(80, space - 18) + 'px',
      });
    };
    position();
    const outside = (e: Event) => {
      if (!element.contains(e.target as Node) && !element.querySelector('dialog[open]')) element.open = false;
    };
    const close = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || element.querySelector('dialog[open]')) return;
      e.stopPropagation();
      element.open = false;
      summary.focus();
    };
    window.addEventListener('resize', position);
    window.addEventListener('scroll', position, true);
    document.addEventListener('pointerdown', outside);
    document.addEventListener('focusin', outside);
    element.addEventListener('keydown', close);
    return () => {
      window.removeEventListener('resize', position);
      window.removeEventListener('scroll', position, true);
      document.removeEventListener('pointerdown', outside);
      document.removeEventListener('focusin', outside);
      element.removeEventListener('keydown', close);
    };
  }, [open]);
  return (
    <details
      ref={ref}
      className={'anx-chat-menu shrink-0 ' + className}
      onToggle={(e) => {
        if (e.target !== e.currentTarget) return;
        setOpen(e.currentTarget.open);
        onOpen?.(e.currentTarget.open);
      }}
    >
      <summary
        aria-label={label}
        title={label}
        data-enabled={!!pressed}
        className="flex min-h-9 min-w-9 cursor-pointer list-none items-center justify-center gap-1 rounded-xl px-1.5"
      >
        {icon}
        {showLabel && <span>{label}</span>}
      </summary>
      <div className="anx-chat-menu-panel fixed z-50 grid gap-2 overflow-auto overscroll-contain rounded-2xl border p-3 text-sm shadow-xl">
        {children}
      </div>
    </details>
  );
}

export function ChatMore({ children }: { children: ReactNode }) {
  return (
    <ChatMenu label="会话菜单" icon={<MoreHorizontal size={20} />} up={false}>
      {children}
    </ChatMenu>
  );
}

export function ChatAdd({ children, attached }: { children: ReactNode; attached: boolean }) {
  return (
    <ChatMenu
      label="添加引用、附图或关联书籍"
      className="anx-chat-add"
      icon={<Plus size={19} />}
      pressed={attached}
    >
      {children}
    </ChatMenu>
  );
}

export function toggleMessageActions(event: PointerEvent<HTMLElement>) {
  if (
    event.pointerType === 'mouse' ||
    (event.target as Element).closest('button, input, select, a, summary, dialog')
  )
    return;
  if (window.getSelection()?.toString()) return;
  const row = event.currentTarget;
  const visible = row.dataset.showActions === 'true';
  row
    .closest('[data-chat-scroll]')
    ?.querySelectorAll('[data-show-actions]')
    .forEach((el) => el.removeAttribute('data-show-actions'));
  if (!visible) row.dataset.showActions = 'true';
}

export function LatestMessage({ latest }: { latest?: () => void }) {
  if (!latest) return null;
  return (
    <button
      type="button"
      title="回到最新消息"
      aria-label="回到最新消息"
      className="grid size-8 shrink-0 place-items-center rounded-full border border-[var(--anx-outline-variant)]"
      onClick={latest}
    >
      <ArrowDown size={16} />
    </button>
  );
}
