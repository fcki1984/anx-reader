import { useEffect, useState } from 'react';
import { X } from 'lucide-react';

interface Options {
  label?: string;
  onClick?: () => void;
  duration?: number;
}
type Notice = Options & { message: string };
const event = 'anx:notice';

export function notify(message: string, options: Options = {}) {
  window.dispatchEvent(new CustomEvent<Notice>(event, { detail: { message, ...options } }));
}

// One transient result at a time. Errors needing input stay with their form.
export function Notifications() {
  const [notice, setNotice] = useState<Notice>();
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
  if (!notice) return null;
  return (
    <div
      role="status"
      className="anx-panel fixed z-[110] inset-x-3 sm:left-auto sm:right-5 sm:max-w-sm flex items-center gap-3 px-4 py-2 text-sm shadow-lg"
      style={{ top: 'calc(env(safe-area-inset-top) + 12px)' }}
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
