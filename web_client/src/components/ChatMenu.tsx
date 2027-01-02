import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { ChatSettingsLink } from './ChatSettingsLink';
import { MoreHorizontal, Plus, Settings2 } from 'lucide-react';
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
    const viewport = window.visualViewport;
    const position = () => {
      const bounds = summary.getBoundingClientRect();
      const row = element.closest('[data-chat-row]');
      const bubble = row?.querySelector('[data-chat-bubble]')?.getBoundingClientRect();
      const width = Math.min(bubble ? 216 : 352, window.innerWidth - 24);
      const left = Math.max(12, Math.min(window.innerWidth - width - 12, bounds.left));
      // A focused search in a bottom sheet can sit entirely behind a mobile
      // keyboard. Keep the menu in the visible area without resizing the book.
      if (
        !up &&
        viewport?.scale === 1 &&
        innerHeight - viewport.height > 80 &&
        panel.contains(document.activeElement)
      ) {
        Object.assign(panel.style, {
          width: width + 'px',
          left: left + 'px',
          top: viewport.offsetTop + 12 + 'px',
          bottom: 'auto',
          maxHeight: Math.max(48, viewport.height - 24) + 'px',
        });
        return;
      }
      if (bubble) {
        // Prefer the empty side of a short message. On a narrow screen,
        // align to the bubble edge rather than covering its final line.
        const rightSide = bounds.right + width + 18 <= window.innerWidth && bounds.left >= bubble.right;
        const leftSide = bounds.left >= width + 18 && bounds.right <= bubble.left;
        if (rightSide || leftSide) {
          const top = Math.max(12, Math.min(window.innerHeight - 360, bounds.top));
          Object.assign(panel.style, {
            width: width + 'px',
            left: (rightSide ? bounds.right + 6 : bounds.left - width - 6) + 'px',
            top: top + 'px',
            bottom: 'auto',
            maxHeight: window.innerHeight - top - 12 + 'px',
          });
          return;
        }
      }
      // A long reply can extend beyond the scrollport. Only its visible
      // intersection needs protecting when choosing above or below.
      const scroll = row?.closest('[data-chat-scroll]')?.getBoundingClientRect();
      const top = bubble && scroll ? Math.max(bubble.top, scroll.top) : bounds.top;
      // The reply actions are below the text. Leave their own trigger
      // reachable when the panel opens underneath a short answer.
      const bottom = bubble && scroll ? Math.min(Math.max(bubble.bottom, bounds.bottom), scroll.bottom) : bounds.bottom;
      const above = bubble
        ? top > window.innerHeight - bottom
        : up
          ? top > 180
          : bottom + 180 > window.innerHeight;
      const space = above ? top : window.innerHeight - bottom;
      Object.assign(panel.style, {
        width: width + 'px',
        left: left + 'px',
        top: above ? 'auto' : bottom + 6 + 'px',
        bottom: above ? window.innerHeight - top + 6 + 'px' : 'auto',
        maxHeight: Math.max(48, space - 18) + 'px',
      });
    };
    position();
    const outside = (e: Event) => {
      if (!element.contains(e.target as Node) && !element.querySelector('dialog[open]')) element.open = false;
    };
    viewport?.addEventListener('resize', position);
    viewport?.addEventListener('scroll', position);
    window.addEventListener('resize', position);
    window.addEventListener('scroll', position, true);
    document.addEventListener('pointerdown', outside);
    document.addEventListener('focusin', outside);
    return () => {
      viewport?.removeEventListener('resize', position);
      viewport?.removeEventListener('scroll', position);
      window.removeEventListener('resize', position);
      window.removeEventListener('scroll', position, true);
      document.removeEventListener('pointerdown', outside);
      document.removeEventListener('focusin', outside);
    };
  }, [open]);
  return (
    <details
      ref={ref}
      className={'anx-chat-menu shrink-0 ' + className}
      onKeyDown={(e) => {
        // Escape can arrive before the browser dispatches the first toggle.
        const menu = e.currentTarget;
        if (e.key !== 'Escape' || !menu.open || menu.querySelector('dialog[open]')) return;
        e.stopPropagation();
        menu.open = false;
        menu.querySelector('summary')?.focus();
      }}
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
    <ChatMenu label="会话菜单" className="anx-current-actions" icon={<MoreHorizontal size={20} />} up={false}>
      {children}
      <ChatSettingsLink item="display"><Settings2 size={16} />AI 会话设置</ChatSettingsLink>
    </ChatMenu>
  );
}

export function ChatAdd({ children, attached }: { children: ReactNode; attached: boolean }) {
  return (
    <ChatMenu
      label="选书、添加引用、附图或关联书籍"
      className="anx-chat-add"
      icon={<Plus size={19} />}
      pressed={attached}
    >
      {children}
    </ChatMenu>
  );
}
