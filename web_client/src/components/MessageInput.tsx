import { cloudState } from '../api/cloudState';
import { useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { CodeXml, Type } from 'lucide-react';
import { libraryStorageKey } from '../api/client';
import { MarkdownDraft, caret, type Selection } from './markdownDraft';
import './message-input.css';

const key = () => libraryStorageKey('localChatScene.enterSendsMessage');
function readPreference() {
  try {
    return cloudState.getItem(key()) === 'true';
  } catch {
    return false;
  }
}
function listen(change: () => void) {
  window.addEventListener('anx:cloud-state', change);
  window.addEventListener('anx-enter-key', change);
  return () => {
    window.removeEventListener('anx:cloud-state', change);
    window.removeEventListener('anx-enter-key', change);
  };
}
function useEnterSends() {
  return useSyncExternalStore(listen, readPreference);
}

export function MessageInputSetting() {
  const enabled = useEnterSends();
  const [failed, setFailed] = useState(false);
  return (
    <section className="anx-panel p-4">
      <label className="flex items-center justify-between gap-4">
        <span>
          回车发送
          <small className="mt-1 block text-sm text-[var(--anx-on-surface-variant)]">
            {enabled ? '按回车发送，Shift + 回车换行。' : '按回车换行，Shift + 回车或点发送按钮发送。'}
            适用于当前云库的 AI 对话和想法。
          </small>
        </span>
        <input
          type="checkbox"
          className="h-5 w-5 shrink-0"
          aria-label="回车发送"
          checked={enabled}
          onChange={(e) => {
            try {
              cloudState.setItem(key(), String(e.target.checked));
              setFailed(false);
              window.dispatchEvent(new Event('anx-enter-key'));
            } catch {
              setFailed(true);
            }
          }}
        />
      </label>
      {failed && <p role="alert">未能保存到云库，请重新连接后核对。</p>}
    </section>
  );
}

type Snapshot = { raw: string; selection: Selection; source: boolean };
type Before = { doc: MarkdownDraft; view: Selection; before: Snapshot };
const readRange = (el: HTMLTextAreaElement): Selection => ({
  start: el.selectionStart,
  end: el.selectionEnd,
  direction: el.selectionDirection,
});

function send(el: HTMLTextAreaElement) {
  const form = el.form;
  const submitter = form?.querySelector<HTMLButtonElement>('button[type=submit]');
  if (form && submitter && !submitter.disabled) form.requestSubmit(submitter);
}

// iOS shrinks the visual viewport, leaving 100dvh and the fixed page bottom
// behind the keyboard. Limit the application to the visible area during editing.
function useKeyboard(view: React.RefObject<HTMLTextAreaElement | null>) {
  useLayoutEffect(() => {
    const input = view.current!;
    const vv = window.visualViewport;
    // A reader sheet follows the keyboard independently. Resizing the root
    // would paginate the EPUB or refit the PDF behind it on every IME resize.
    const owner = () => input.closest<HTMLElement>(
      '[data-reader-overlay="sheet"], [data-reader-discussion], #root > .h-dvh',
    );
    let frame = owner();
    if (!vv || !frame) return;
    const resize = () => {
      const current = owner();
      if (current && current !== frame) {
        reset();
        frame = current;
      }
      if (!frame) return;
      if (vv.scale === 1 && innerHeight - vv.height > 80) {
        frame.style.setProperty('--anx-keyboard-height', vv.height + 'px');
        frame.style.setProperty('--anx-keyboard-top', vv.offsetTop + 'px');
        frame.dataset.keyboard = 'true';
      } else reset();
    };
    const reset = () => {
      if (!frame) return;
      frame.style.removeProperty('--anx-keyboard-height');
      frame.style.removeProperty('--anx-keyboard-top');
      delete frame.dataset.keyboard;
    };
    // Blurring a focused textarea expands the frame between mousedown and
    // click. Keep Send under the pointer until the form receives that click.
    const retainFocus = (event: MouseEvent) => {
      if (
        frame?.dataset.keyboard &&
        event.target instanceof Element &&
        event.target.closest('button[type="submit"]')
      )
        event.preventDefault();
    };
    let attached = false;
    const focus = () => {
      attached = true;
      input.form?.addEventListener('mousedown', retainFocus);
      vv.addEventListener('resize', resize);
      vv.addEventListener('scroll', resize);
      resize();
    };
    const blur = () => {
      attached = false;
      input.form?.removeEventListener('mousedown', retainFocus);
      vv.removeEventListener('resize', resize);
      vv.removeEventListener('scroll', resize);
      reset();
    };
    input.addEventListener('focus', focus);
    input.addEventListener('blur', blur);
    return () => {
      input.removeEventListener('focus', focus);
      input.removeEventListener('blur', blur);
      if (attached) blur();
    };
  }, [view]);
}

interface Props {
  scope?: string;
  value: string;
  onChange: (markdown: string) => void;
  placeholder?: string;
  disabled?: boolean;
  editing?: boolean;
  'data-testid'?: string;
}

export function MessageInput({ scope, value, onChange, placeholder, disabled, editing, ...props }: Props) {
  const enterSends = useEnterSends() && !editing;
  const input = useRef<HTMLTextAreaElement>(null);
  const mirror = useRef<HTMLDivElement>(null);
  useKeyboard(input);
  const [source, setSource] = useState(false);
  const [hint, setHint] = useState(false);
  const notice = useRef<HTMLDivElement>(null);
  const doc = useMemo(() => new MarkdownDraft(value, source), [value, source]);
  const pending = useRef<Snapshot | null>(null);
  const last = useRef<Snapshot | null>(null);
  const before = useRef<Before | null>(null);
  const composing = useRef<Before | null>(null);
  const [preedit, setPreedit] = useState<string>();
  const past = useRef<Snapshot[]>([]),
    future = useRef<Snapshot[]>([]);
  const [revision, render] = useState(0);
  const latest = useRef(value);
  const active = useRef(scope);
  const lineBreak = useRef(false);
  const text = preedit ?? doc.visible;
  const decorated =
    !source &&
    preedit === undefined &&
    doc.runs.some((run) => run.heading || run.quote || run.inline !== 'normal');
  const singleHeading = decorated && !text.includes('\n') ? doc.runs[0]?.heading : 0;

  // The hint floats above the field. It must not move or cover Send.
  useLayoutEffect(() => {
    if (!hint || !notice.current) return;
    const message = notice.current;
    const position = () => {
      const field = input.current!.getBoundingClientRect();
      message.style.top = field.top + 'px';
      message.style.left =
        Math.max(
          12,
          Math.min(
            innerWidth - message.offsetWidth - 12,
            field.left + (field.width - message.offsetWidth) / 2,
          ),
        ) + 'px';
    };
    position();
    const timeout = setTimeout(() => setHint(false), 3000);
    window.addEventListener('resize', position);
    window.addEventListener('scroll', position, true);
    const observer = typeof ResizeObserver !== 'undefined' && new ResizeObserver(position);
    if (observer) observer.observe(input.current!);
    return () => {
      clearTimeout(timeout);
      window.removeEventListener('resize', position);
      window.removeEventListener('scroll', position, true);
      if (observer) observer.disconnect();
    };
  }, [hint]);

  function snapshot(): Before {
    const view = readRange(input.current!);
    const previous = last.current;
    const mapped = previous?.raw === value ? doc.toView(previous.selection) : undefined;
    const selection =
      previous && mapped?.start === view.start && mapped.end === view.end
        ? previous.selection
        : doc.toRaw(view);
    return { doc, view, before: { raw: value, selection, source } };
  }

  function apply(next: Snapshot) {
    pending.current = next;
    latest.current = next.raw;
    if (next.raw !== value) onChange(next.raw);
    setSource(next.source);
    render((n) => n + 1);
  }

  function restore(redo: boolean) {
    const from = redo ? future : past,
      to = redo ? past : future;
    const next = from.current.pop();
    if (!next) return;
    to.current.push(snapshot().before);
    apply(next);
  }

  function update(el: HTMLTextAreaElement, base: Before) {
    const next = readRange(el);
    const result = source
      ? { raw: el.value, selection: next }
      : base.doc.edit(el.value, base.view, next, base.before.selection);
    if (composing.current) {
      // Never replace the platform's pre-edit text or move its caret. Persist
      // the draft nonetheless, including when a mobile browser is suspended.
      setPreedit(el.value);
      latest.current = result.raw;
      if (result.raw !== value) onChange(result.raw);
      return;
    }
    if (base.before.raw !== result.raw) {
      past.current.push(base.before);
      if (past.current.length > 80) past.current.shift();
      future.current = [];
    }
    apply({ ...result, source });
  }

  useLayoutEffect(() => {
    const el = input.current!;
    if (typeof ResizeObserver === 'undefined') return;
    // The mirror and textarea share a grid row. Changing the mirror width
    // inside ResizeObserver can resize the observed textarea again in WebKit.
    let frame = 0;
    const observer = new ResizeObserver(() => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => {
        if (mirror.current) mirror.current.style.width = el.clientWidth + 'px';
        // A shorter editor can leave the end caret below the visible lines.
        if (el === document.activeElement && el.selectionStart === el.value.length &&
            el.closest('[data-keyboard="true"]')) el.scrollTop = el.scrollHeight;
      });
    });
    observer.observe(el);
    return () => {
      observer.disconnect();
      cancelAnimationFrame(frame);
    };
  }, []);

  useLayoutEffect(() => {
    const el = input.current!;
    if (latest.current !== value || active.current !== scope) {
      if (active.current !== scope) setSource(false);
      setHint(false);
      active.current = scope;
      last.current = pending.current = before.current = composing.current = null;
      setPreedit(undefined);
      past.current = [];
      future.current = [];
      latest.current = value;
    }
    const next = pending.current;
    if (next && next.raw === value && next.source === source) {
      const s = doc.toView(next.selection);
      el.setSelectionRange(s.start, s.end, s.direction);
      last.current = next;
      pending.current = null;
    }
    if (mirror.current) {
      mirror.current.style.width = el.clientWidth + 'px';
      mirror.current.scrollTop = el.scrollTop;
    }
    const onBefore = (e: InputEvent) => {
      if (disabled || composing.current || e.isComposing) return;
      if (e.inputType === 'historyUndo' || e.inputType === 'historyRedo') {
        if (e.cancelable) {
          e.preventDefault();
          restore(e.inputType === 'historyRedo');
        }
        return;
      }
      if (
        enterSends &&
        !lineBreak.current &&
        e.cancelable &&
        ['insertLineBreak', 'insertParagraph'].includes(e.inputType)
      ) {
        e.preventDefault();
        send(el);
        return;
      }
      before.current = snapshot();
    };
    el.addEventListener('beforeinput', onBefore);
    return () => el.removeEventListener('beforeinput', onBefore);
  }, [value, scope, source, revision, disabled, enterSends, preedit]);

  const toggle = () => {
    if (composing.current) return;
    const next = snapshot().before;
    setHint(source);
    apply({ ...next, source: !source });
    input.current!.focus({ preventScroll: true });
  };
  const buttonTitle = source ? '显示 Markdown 样式' : '显示 Markdown 源码';
  return (
    <div
      className="anx-message-input"
      data-source={source}
      data-filled={!!text}
      data-heading={singleHeading || undefined}
    >
      <textarea
        {...props}
        ref={input}
        rows={1}
        placeholder={placeholder}
        aria-label={placeholder}
        disabled={disabled}
        enterKeyHint={enterSends ? 'send' : 'enter'}
        value={text}
        data-decorated={decorated}
        onScroll={(e) => {
          if (mirror.current) mirror.current.scrollTop = e.currentTarget.scrollTop;
        }}
        onChange={(e) => {
          const el = e.currentTarget;
          const base = composing.current ??
            before.current ?? {
              doc,
              view: caret(doc.visible.length),
              before: { raw: value, source, selection: caret(value.length) },
            };
          before.current = null;
          update(el, base);
        }}
        onCompositionStart={() => {
          composing.current = snapshot();
          before.current = null;
        }}
        onCompositionEnd={(e) => {
          const base = composing.current;
          composing.current = null;
          setPreedit(undefined);
          if (base) update(e.currentTarget, base);
        }}
        onKeyUp={() => {
          lineBreak.current = false;
        }}
        onKeyDown={(e) => {
          const el = e.currentTarget;
          lineBreak.current = false;
          if (composing.current || e.nativeEvent.isComposing || (e.keyCode === 229 && e.key === 'Enter')) {
            lineBreak.current = true;
            return;
          }
          if ((e.ctrlKey || e.metaKey) && !e.altKey && ['z', 'y'].includes(e.key.toLowerCase())) {
            e.preventDefault();
            restore(e.shiftKey || e.key.toLowerCase() === 'y');
            return;
          }
          if (e.key !== 'Enter') return;
          if (editing || e.ctrlKey || e.metaKey || e.altKey || e.shiftKey === enterSends) {
            lineBreak.current = true;
            return;
          }
          e.preventDefault();
          if (!e.repeat) send(el);
        }}
      />
      <div ref={mirror} className="anx-message-format" aria-hidden="true">
        {decorated
          ? doc.runs.map((r) => (
              <span
                key={r.offset}
                data-format={r.inline}
                data-heading={r.heading || undefined}
                data-quote={r.quote || undefined}
              >
                {r.text}
              </span>
            ))
          : text}
      </div>
      {hint && (
        <div ref={notice} role="status" className="anx-message-hint">
          边写边看仅支持常用 Markdown。复杂格式可切到源码查看。
        </div>
      )}
      {text !== '' && (
        <button
          type="button"
          className="anx-source-toggle"
          aria-label={buttonTitle}
          title={buttonTitle}
          disabled={disabled}
          onMouseDown={(e) => e.preventDefault()}
          onClick={toggle}
        >
          {source ? <Type size={18} /> : <CodeXml size={18} />}
        </button>
      )}
    </div>
  );
}
