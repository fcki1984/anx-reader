import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { X } from 'lucide-react';

interface Options {
  label?: string;
  onClick?: () => void;
  duration?: number;
}
type Notice = Options & { message: string };
const event = 'anx:notice';

// The host toolbar sits above the WebView. Give the WebView its top edge
// while the app's notice is visible, including after a route change.
let visible = false;
const listeners = new Set<() => void>();
function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}
function setVisible(next: boolean) {
  visible = next;
  listeners.forEach((listener) => listener());
}
export function useNoticeVisible() {
  return useSyncExternalStore(subscribe, () => visible);
}

export function notify(message: string, options: Options = {}) {
  window.dispatchEvent(new CustomEvent<Notice>(event, { detail: { message, ...options } }));
}

// One transient result at a time. Errors needing input stay with their form.
export function Notifications() {
  const [notice, setNotice] = useState<Notice>();
  const panel = useRef<HTMLDivElement>(null);
  const shown = !!notice;
  useLayoutEffect(() => {
    if (!shown) return;
    setVisible(true);
    return () => setVisible(false);
  }, [shown]);
  useEffect(() => {
    const receive = (e: Event) => setNotice((e as CustomEvent<Notice>).detail);
    window.addEventListener(event, receive);
    return () => window.removeEventListener(event, receive);
  }, []);
  useEffect(() => {
    if (!notice) return;
    const timeout = window.setTimeout(() => setNotice(undefined), notice.duration ?? 4000);
    return () => window.clearTimeout(timeout);
  }, [notice]);
  useLayoutEffect(() => {
    const el = panel.current;
    const header = document.querySelector<HTMLElement>('.anx-shelf-header');
    if (!el || !header) return;
    // Keep the connection, import and trash buttons available. The shelf can
    // reopen scrolled and the header may wrap when the font or viewport changes.
    const position = () => {
      el.style.setProperty('--shelf-header', header.offsetHeight + 'px');
    };
    position();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(position);
    observer.observe(header);
    return () => observer.disconnect();
  }, [notice]);
  if (!notice) return null;
  return (
    <div
      ref={panel}
      role="status"
      className="anx-panel fixed z-[110] inset-x-3 min-[601px]:left-auto min-[601px]:right-5 min-[601px]:max-w-[min(24rem,100vw-148px)] flex items-center gap-3 px-4 py-2 text-sm shadow-lg"
      style={{ top: 'max(calc(env(safe-area-inset-top, 0px) + 12px), var(--shelf-header, 0px))' }}
    >
      <span className="min-w-0 flex-1 break-words">{notice.message}</span>
      {notice.onClick && notice.label && (
        <button
          type="button"
          className="shrink-0 py-2 font-semibold text-[var(--anx-primary)]"
          onClick={() => {
            setNotice(undefined);
            notice.onClick?.();
          }}
        >
          {notice.label}
        </button>
      )}
      <button type="button" aria-label="关闭通知" className="p-2" onClick={() => setNotice(undefined)}>
        <X size={16} />
      </button>
    </div>
  );
}
