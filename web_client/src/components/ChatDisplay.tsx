import { defaultFormat, type ChatFormat } from './chatFormat';
import './chat-format.css';
import { cloudState } from '../api/cloudState';
import { useEffect, useState, type CSSProperties } from 'react';
import { libraryStorageKey } from '../api/client';

type Display = ChatFormat & {
  font: number;
  sessions: 'adaptive' | 'side' | 'single';
  mode: 'adaptive' | 'popup' | 'split';
  edge: 'right' | 'bottom';
  width?: number;
  height: number;
};
const defaults: Display = {
  ...defaultFormat,
  font: 16,
  sessions: 'adaptive',
  mode: 'adaptive',
  edge: 'right',
  height: 400,
};
const changed = 'anx:chat-display';
const key = () => libraryStorageKey('chat.display');
function saved(): Partial<Display> {
  try {
    const value = JSON.parse(cloudState.getItem(key()) ?? 'null');
    if (value && typeof value === 'object' && !Array.isArray(value)) return value;
  } catch {
    /* An invalid old setting can be replaced by a new choice. */
  }
  return {};
}
function load(): Display {
  const raw = saved();
  const valid = (value: number | undefined, min: number, max: number): value is number =>
    typeof value === 'number' && Number.isInteger(value) && value >= min && value <= max;
  const format = { ...defaultFormat };
  for (const field of Object.keys(defaultFormat) as (keyof ChatFormat)[]) {
    const value = raw[field];
    if (typeof value === 'boolean') format[field] = value;
  }
  return {
    ...format,
    font: valid(raw.font, 10, 24) ? raw.font : defaults.font,
    // Older records lack an auto flag. Keep every saved width, including 320.
    width: valid(raw.width, 280, 800) ? raw.width : undefined,
    height: valid(raw.height, 320, 800) ? raw.height : defaults.height,
    sessions: raw.sessions === 'side' || raw.sessions === 'single' ? raw.sessions : 'adaptive',
    mode: raw.mode === 'popup' || raw.mode === 'split' ? raw.mode : 'adaptive',
    edge: raw.edge === 'bottom' ? 'bottom' : 'right',
  };
}

export function useChatDisplay() {
  const [values, setValues] = useState(load);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    const refresh = (event: Event) => {
      if (event.type === changed || (event as CustomEvent<string[]>).detail.includes(key()))
        setValues(load());
    };
    window.addEventListener(changed, refresh);
    window.addEventListener('anx:cloud-state', refresh);
    return () => {
      window.removeEventListener(changed, refresh);
      window.removeEventListener('anx:cloud-state', refresh);
    };
  }, []);
  const update = (patch: Partial<Display>) => {
    // Send only intentional fields. Two profiles can choose a first font and
    // a first width concurrently without overwriting each other's defaults.
    const next = { ...saved(), ...patch };
    try {
      cloudState.setItem(key(), JSON.stringify(next));
      setFailed(false);
    } catch {
      setFailed(true);
    }
    window.dispatchEvent(new Event(changed));
  };
  return { values, update, failed };
}

export function ChatFontButtons({ display }: { display: ReturnType<typeof useChatDisplay> }) {
  const {
    values: { font },
    update,
  } = display;
  return (
    <>
      <button
        type="button"
        aria-label="减小会话字号"
        title={'减小会话字号 · ' + font + ' px'}
        disabled={font <= 10}
        onClick={() => update({ font: font - 1 })}
      >
        A−
      </button>
      <button
        type="button"
        aria-label="增大会话字号"
        title={'增大会话字号 · ' + font + ' px'}
        disabled={font >= 24}
        onClick={() => update({ font: font + 1 })}
      >
        A+
      </button>
    </>
  );
}

// The setting records a deliberate size, never a clamped value from another screen.
export function automaticChatWidth(screen: number) {
  return Math.max(280, Math.min(800, Math.round(screen / 30) * 10));
}

function BookLayout({ display }: { display: ReturnType<typeof useChatDisplay> }) {
  const { values: v, update } = display;
  const [suggested, setSuggested] = useState(() => automaticChatWidth(innerWidth));
  useEffect(() => {
    const resize = () => setSuggested(automaticChatWidth(innerWidth));
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, []);
  const slider = (field: 'width' | 'height', label: string, min: number, max: number) => (
    <label className="block">
      <span className="flex items-center justify-between">
        {label}
        <output>{v[field] === undefined ? '自动' : v[field] + ' px'}</output>
      </span>
      <input
        className="mt-2 w-full"
        type="range"
        min={min}
        max={max}
        step={10}
        aria-label={label}
        value={v[field] ?? suggested}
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
          {v.edge === 'bottom' ? (
            slider('height', '分屏高度', 320, 800)
          ) : (
            <div className="space-y-2">
              {slider('width', '分屏宽度', 280, 800)}
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span>自动宽度约为屏幕的三分之一，范围为 280 至 800 px。</span>
                {v.width !== undefined && (
                  <button
                    type="button"
                    className="min-h-10 rounded-full border border-[var(--anx-outline-variant)] px-3"
                    onClick={() => update({ width: undefined })}
                  >
                    恢复自动宽度
                  </button>
                )}
              </div>
            </div>
          )}
        </>
      )}
      <p>分屏时可拖动分隔线。空间不足或同时打开参考书时自动弹出，可在对话顶部展开至全屏。</p>
    </>
  );
}
export function BookChatDisplaySettings() {
  const display = useChatDisplay();
  return (
    <section className="anx-panel space-y-4 p-4 text-sm">
      <p>适用于当前云库的书内对话。</p>
      <BookLayout display={display} />
      {display.failed && <p role="alert">未能保存显示设置，请重新连接云库后核对。</p>}
    </section>
  );
}
export function ChatDisplaySettings() {
  const { values: v, update, failed } = useChatDisplay();
  const markdownOff = !v.markdownUser && !v.markdownAnswer && !v.markdownPreview;
  const toggle = (field: keyof ChatFormat, label: string, disabled = false) => (
    <label>
      <span>{label}</span>
      <input type="checkbox" role="switch" checked={v[field]} aria-label={label} disabled={disabled}
        onChange={(event) => update({ [field]: event.currentTarget.checked })} />
    </label>
  );
  return (
    <>
      <section className="anx-panel anx-chat-display" aria-label="AI 会话设置">
        <fieldset>
          <legend>Markdown</legend>
          {toggle('markdownUser', '在用户消息中渲染 Markdown')}
          {toggle('markdownAnswer', '在回答消息中渲染 Markdown')}
          {toggle('markdownPreview', '在文件和引用预览中渲染 Markdown')}
        </fieldset>
        <fieldset>
          <legend>工具与过程</legend>
          {toggle('expandDetails', '始终展开详细信息')}
          {toggle('foldSteps', '折叠中间步骤')}
        </fieldset>
        <fieldset>
          <legend>代码块</legend>
          {toggle('foldCode', '默认折叠代码块', markdownOff)}
          {toggle('highlightCode', '代码语法高亮', markdownOff)}
          {toggle('wrapCode', '长行自动换行', markdownOff)}
        </fieldset>
        <fieldset>
          <legend>外观</legend>
          <label>
            会话字号
            <span className="flex items-center gap-2">
              <input type="range" min={10} max={24} step={1} aria-label="会话字号"
                value={v.font} onChange={(e) => update({ font: Number(e.target.value) })} />
              <output>{v.font} px</output>
            </span>
          </label>
        </fieldset>
        {failed && <p role="alert">未能保存会话设置，请重新连接云库后核对。</p>}
      </section>
      <section className="anx-panel space-y-4 p-4 text-sm">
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
        <p>全局和书内对话共用当前云库的会话设置。</p>
      </section>
      <BookChatDisplaySettings />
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
          height: 'min(var(--anx-chat-size, ' + v.height + 'px), 60%, 100% - 260px)',
        }
      : {
          position: 'relative',
          inset: 'auto',
          width:
            'min(var(--anx-chat-size, ' + (v.width ?? automaticChatWidth(width)) + 'px), 65%, 100% - 320px)',
          height: '100%',
        };
  return {
    vertical: active && !popup && bottom,
    style,
    layout: popup ? 'popup' : v.edge,
    className: 'z-30 flex min-h-0 min-w-0 shrink-0 flex-col overflow-hidden border-l border-t shadow-xl',
  };
}
