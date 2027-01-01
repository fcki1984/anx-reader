import { useLayoutEffect, useRef, useState } from 'react';
import { notify } from './Notifications';

// A rendering window only. Keep the entire field, including separators.
// Putting all lines in one native textarea can stall even unrelated edits.
const windowSize = 16 * 1024;
function split(value: string) {
  const pages: string[] = [];
  let start = 0;
  while (value.length - start > windowSize) {
    let end = start + windowSize;
    if (/[\uD800-\uDBFF]/.test(value[end - 1]) || (value[end - 1] === '\r' && value[end] === '\n')) end--;
    pages.push(value.slice(start, end));
    start = end;
  }
  pages.push(value.slice(start));
  return pages;
}

type View = { parts: string[]; page: number };
export function BookDescription({ initial, onChange, className }: {
  initial: string;
  onChange: (value: string) => void;
  className: string;
}) {
  const [view, setView] = useState<View>(() => ({ parts: split(initial), page: 0 }));
  const [undo, setUndo] = useState<View>();
  const { parts, page } = view;
  const last = parts.length - 1;
  const ref = useRef<HTMLTextAreaElement>(null);
  const caret = useRef<number | null>(null);
  useLayoutEffect(() => {
    if (ref.current && caret.current !== null) {
      ref.current.setSelectionRange(caret.current, caret.current);
      ref.current.scrollTop = caret.current ? ref.current.scrollHeight : 0;
      caret.current = null;
    }
  }, [view]);

  function update(next: View, before?: View) {
    setUndo(before);
    setView(next);
    onChange(next.parts.join(''));
  }
  function change(text: string, cursor: number, pasted = false) {
    const pieces = split(text);
    const next = [...parts.slice(0, page), ...pieces, ...parts.slice(page + 1)];
    let index = 0;
    if (pasted || pieces.length > 1) {
      while (index < pieces.length - 1 && cursor > pieces[index].length) cursor -= pieces[index++].length;
      caret.current = cursor;
    }
    update({ parts: next, page: page + index }, pasted ? view : undefined);
  }
  function show(next: number) {
    caret.current = 0;
    setView({ parts, page: next });
  }
  return (
    <div>
      <label className="block">
        简介
        <textarea
          className={className}
          ref={ref}
          rows={last ? 6 : 3}
          value={parts[page]}
          onChange={({ currentTarget: t }) => change(t.value, t.selectionStart)}
          onPaste={(event) => {
            const t = event.currentTarget;
            const pasted = event.clipboardData.getData('text/plain');
            if (t.value.length - (t.selectionEnd - t.selectionStart) + pasted.length <= windowSize) return;
            event.preventDefault();
            const text = pasted.replace(/\r\n?/g, '\n');
            change(t.value.slice(0, t.selectionStart) + text + t.value.slice(t.selectionEnd),
              t.selectionStart + text.length, true);
          }}
        />
      </label>
      {!!last && (
        <div className="flex flex-wrap items-center gap-x-3 text-sm">
          <span role="status">第 {page + 1} / {parts.length} 段，保存时合并全部内容</span>
          <button type="button" className="min-h-9" disabled={!page} onClick={() => show(0)}>开头</button>
          <button type="button" className="min-h-9" disabled={!page} onClick={() => show(page - 1)}>上一段</button>
          <button type="button" className="min-h-9" disabled={page === last} onClick={() => show(page + 1)}>下一段</button>
          <button type="button" className="min-h-9" disabled={page === last} onClick={() => show(last)}>末尾</button>
          <button type="button" className="min-h-9" onClick={async () => {
            try {
              await navigator.clipboard.writeText(parts.join(''));
              notify('已复制完整简介。');
            } catch {
              notify('无法访问剪贴板，请检查浏览器权限。');
            }
          }}>复制完整简介</button>
          <button type="button" className="min-h-9" onClick={() => update({ parts: [''], page: 0 }, view)}>清空简介</button>
        </div>
      )}
      {undo && <button type="button" className="min-h-9 text-sm" onClick={() => update(undo)}>撤销本次{last ? '粘贴' : '清空'}</button>}
    </div>
  );
}
