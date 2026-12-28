import { useEffect, useState, type CSSProperties } from 'react';
import { ArrowDown, Type } from 'lucide-react';
import { libraryStorageKey } from '../api/client';
import { ReferenceDialog } from '../reader/ReferenceDialog';

type Display = {
  font: number;
  sessions: 'adaptive' | 'side' | 'single';
  mode: 'adaptive' | 'popup' | 'split';
  edge: 'right' | 'bottom';
  width: number;
  height: number;
};
const defaults: Display = {
  font: 17,
  sessions: 'adaptive',
  mode: 'adaptive',
  edge: 'right',
  width: 320,
  height: 400,
};
const changed = 'anx:chat-display';
const key = () => libraryStorageKey('chat.display');
function load(): Display {
  try {
    const raw = JSON.parse(localStorage.getItem(key()) ?? 'null');
    if (!raw) return defaults;
    const valid = (value: number, min: number, max: number) =>
      Number.isInteger(value) && value >= min && value <= max;
    return {
      font: valid(raw.font, 10, 24) ? raw.font : defaults.font,
      width: valid(raw.width, 280, 800) ? raw.width : defaults.width,
      height: valid(raw.height, 320, 800) ? raw.height : defaults.height,
      sessions: ['side', 'single'].includes(raw.sessions) ? raw.sessions : 'adaptive',
      mode: ['popup', 'split'].includes(raw.mode) ? raw.mode : 'adaptive',
      edge: raw.edge === 'bottom' ? 'bottom' : 'right',
    };
  } catch {
    return defaults;
  }
}

export function useChatDisplay() {
  const [values, setValues] = useState(load);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    const refresh = (event: Event) => {
      if (event instanceof StorageEvent && event.key && event.key !== key()) return;
      setValues(event instanceof CustomEvent ? event.detail : load());
    };
    window.addEventListener(changed, refresh);
    window.addEventListener('storage', refresh);
    return () => {
      window.removeEventListener(changed, refresh);
      window.removeEventListener('storage', refresh);
    };
  }, []);
  const update = (patch: Partial<Display>) => {
    const next = { ...values, ...patch };
    try {
      localStorage.setItem(key(), JSON.stringify(next));
      setFailed(false);
    } catch {
      setFailed(true);
    }
    window.dispatchEvent(new CustomEvent(changed, { detail: next }));
  };
  return { values, update, failed };
}

function BookLayout({ display }: { display: ReturnType<typeof useChatDisplay> }) {
  const { values: v, update } = display;
  const slider = (field: 'width' | 'height', label: string, min: number, max: number) => (
    <label className="block">
      <span className="flex items-center justify-between">
        {label}
        <output>{v[field]} px</output>
      </span>
      <input
        className="mt-2 w-full"
        type="range"
        min={min}
        max={max}
        step={10}
        aria-label={label}
        value={v[field]}
        onChange={(e) => update({ [field]: Number(e.target.value) })}
      />
    </label>
  );
  return (
    <>
      <label className="block">
        显示模式
        <select
          className="anx-field mt-1"
          aria-label="书内对话显示模式"
          value={v.mode}
          onChange={(e) => update({ mode: e.target.value as Display['mode'] })}
        >
          <option value="adaptive">自适应</option>
          <option value="popup">弹出</option>
          <option value="split">分屏</option>
        </select>
      </label>
      {v.mode !== 'popup' && (
        <>
          <label className="block">
            面板位置
            <select
              className="anx-field mt-1"
              aria-label="面板位置"
              value={v.edge}
              onChange={(e) => update({ edge: e.target.value as Display['edge'] })}
            >
              <option value="right">右侧</option>
              <option value="bottom">底部</option>
            </select>
          </label>
          {v.edge === 'bottom'
            ? slider('height', '分屏高度', 320, 800)
            : slider('width', '分屏宽度', 280, 800)}
        </>
      )}
      <p>自适应模式在窄屏时弹出对话。分屏会按屏幕大小缩放，空间不足或同时打开参考书时自动改为弹出。</p>
    </>
  );
}
export function BookChatDisplaySettings() {
  const display = useChatDisplay();
  return (
    <section className="anx-panel space-y-4 p-4 text-sm">
      <p>仅应用于此浏览器当前云库的书内对话。</p>
      <BookLayout display={display} />
      {display.failed && <p role="alert">浏览器无法保存显示设置，仅本次生效。</p>}
    </section>
  );
}
export function ChatDisplay({
  display,
  book = false,
  latest,
}: {
  display: ReturnType<typeof useChatDisplay>;
  book?: boolean;
  latest?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const { values: v, update } = display;
  return (
    <>
      {latest && (
        <button
          type="button"
          className="grid size-8 shrink-0 place-items-center rounded-lg border"
          title="回到最新消息"
          onClick={latest}
        >
          <ArrowDown size={16} />
        </button>
      )}
      <button
        type="button"
        className="grid size-8 shrink-0 place-items-center rounded-lg border"
        aria-label="对话显示设置"
        title="对话显示设置"
        onClick={() => setOpen(true)}
      >
        <Type size={16} />
      </button>
      {open && (
        <ReferenceDialog title="对话显示设置" onClose={() => setOpen(false)}>
          <div className="space-y-4 overflow-auto px-1 pb-1">
            <label className="block">
              <span className="flex items-center justify-between">
                会话字号<output>{v.font} px</output>
              </span>
              <input
                className="mt-2 w-full"
                type="range"
                min={10}
                max={24}
                step={1}
                aria-label="会话字号"
                value={v.font}
                onChange={(e) => update({ font: Number(e.target.value) })}
              />
            </label>
            {book ? (
              <BookLayout display={display} />
            ) : (
              <>
                <label className="block">
                  会话列表
                  <select
                    className="anx-field mt-1"
                    aria-label="会话列表布局"
                    value={v.sessions}
                    onChange={(e) => update({ sessions: e.target.value as Display['sessions'] })}
                  >
                    <option value="adaptive">自适应</option>
                    <option value="side">并排显示</option>
                    <option value="single">按需展开</option>
                  </select>
                </label>
                <p>自适应在宽屏并排显示。空间不足时可用「会话列表」切换对话。</p>
              </>
            )}
            <p className="text-xs opacity-70">字号在全局和书内共用。显示设置只保存在本浏览器的当前云库。</p>
            {display.failed && <p role="alert">浏览器无法保存显示设置，仅本次生效。</p>}
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}

// Keep the same mounted conversation across reader layout changes. The book
// needs room for a page and the panel needs room for both text and composer.
export function useReaderChatLayout(active: boolean, reference = false) {
  const { values: v } = useChatDisplay();
  const [screen, setScreen] = useState(() => [innerWidth, innerHeight]);
  useEffect(() => {
    if (!active) return;
    const resize = () => setScreen([innerWidth, innerHeight]);
    resize();
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, [active]);
  const [width, height] = screen;
  const bottom = v.edge === 'bottom';
  const popup =
    reference ||
    v.mode === 'popup' ||
    (v.mode === 'adaptive' && width < 600) ||
    (bottom ? height < 680 : width < 600);
  const style: CSSProperties = popup
    ? {
        position: 'absolute',
        inset: 'auto 0 0',
        marginInline: 'auto',
        width: 'min(100%, 680px)',
        height: 'min(95%, max(480px, 72%))',
        borderRadius: '18px 18px 0 0',
      }
    : bottom
      ? {
          position: 'relative',
          inset: 'auto',
          width: '100%',
          height: 'min(' + v.height + 'px, 60%, 100% - 260px)',
        }
      : {
          position: 'relative',
          inset: 'auto',
          width: 'min(' + v.width + 'px, 65%, 100% - 320px)',
          height: '100%',
        };
  return {
    vertical: active && !popup && bottom,
    style,
    layout: popup ? 'popup' : v.edge,
    className: 'z-30 flex min-h-0 min-w-0 shrink-0 flex-col overflow-hidden border-l border-t shadow-xl',
  };
}
