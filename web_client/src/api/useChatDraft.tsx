import { useEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from './client';
import { storageWarning } from './readingOutbox';

const acknowledged = 'anx:chat-draft-consumed';
// If storage is blocked, the status banner warns the reader. Switching
// conversations should still preserve local edits for this page's lifetime.
const unsaved = new Map<string, string>();

// Keep the original key so existing drafts and both chat entry points agree.
function primary(session: string, book: string) {
  return libraryStorageKey('draft.' + JSON.stringify(['ai', session, session ? '' : book]));
}

function read(key: string) {
  if (unsaved.has(key)) return unsaved.get(key)!;
  try {
    return localStorage.getItem(key) ?? '';
  } catch {
    return '';
  }
}

function copies(base: string) {
  const keys = new Set([base, ...unsaved.keys()]);
  try {
    for (const key of Object.keys(localStorage)) keys.add(key);
  } catch {}
  return [...keys].filter((key) => (key === base || key.startsWith(base + ':')) && read(key));
}

function write(key: string, text: string) {
  try {
    if (text) localStorage.setItem(key, text);
    else localStorage.removeItem(key);
    unsaved.delete(key);
  } catch {
    unsaved.set(key, text);
    storageWarning();
  }
}

// Never overwrite another editor's draft. Create a second slot only if the
// stored text changed underneath this editor. Reopening offers both versions.
export function useChatDraft(session: string, book: string) {
  const base = primary(session, book);
  const [, render] = useReducer((n) => n + 1, 0);
  const editor = useMemo(() => {
    const keys = copies(base);
    let key = keys[0] ?? base;
    try {
      const current = sessionStorage.getItem(base);
      if (current && keys.includes(current)) key = current;
    } catch {}
    return { key, keys, text: read(key), edited: false, revision: 0, stale: false };
  }, [base]);
  const slot = editor.key;
  const draft = editor.text;
  const revision = editor.revision;
  function refresh() {
    editor.keys = copies(base);
    // Session storage holds only the selected key, never another copy of the text.
    try {
      if (editor.text && editor.key !== base) sessionStorage.setItem(base, editor.key);
      else if (editor.key === base || sessionStorage.getItem(base) === editor.key)
        sessionStorage.removeItem(base);
    } catch {}
    render();
  }
  function fork() {
    editor.key = base + ':' + crypto.getRandomValues(new Uint32Array(4)).join('-');
  }
  useEffect(() => {
    function changed(e: StorageEvent) {
      if (e.key && e.key !== base && !e.key.startsWith(base + ':')) return;
      if (read(editor.key) !== editor.text) {
        if (editor.edited && editor.text && read(editor.key)) {
          fork();
          write(editor.key, editor.text);
        } else {
          // A different tab may have sent or replaced the loaded text. Never
          // insert its new text under this tab's picture or selected quotes.
          editor.stale = !!editor.text;
        }
      }
      refresh();
    }
    // storage events are not delivered back to the same window. A pending
    // write may finish after closing and reopening this composer.
    function consumed(event: Event) {
      if ((event as CustomEvent<string>).detail !== editor.key || read(editor.key)) return;
      editor.text = '';
      editor.edited = editor.stale = false;
      refresh();
    }
    window.addEventListener(acknowledged, consumed);
    window.addEventListener('storage', changed);
    return () => {
      window.removeEventListener(acknowledged, consumed);
      window.removeEventListener('storage', changed);
    };
  }, [editor]);
  function setDraft(text: string) {
    const conflict = read(editor.key) !== editor.text;
    if (conflict) fork();
    editor.text = text;
    editor.edited = true;
    editor.stale = false;
    editor.revision++;
    write(editor.key, text);
    if (conflict || !text || !editor.keys.includes(editor.key)) refresh();
    else render();
  }
  function clearSubmitted(id: string, continuing = true) {
    if (primary(session, book) !== base) return;
    // During the first write the reader may already be typing a follow-up.
    // Move only this editor's new text, only after the new thread exists.
    if (editor.revision !== revision) {
      if (continuing && !session && editor.edited && editor.text) {
        const target = primary(id, '');
        if (!read(target) && read(editor.key) === editor.text) {
          write(target, editor.text);
          if (!unsaved.has(target) || unsaved.has(editor.key)) write(editor.key, '');
        }
      }
      return;
    }
    if (read(editor.key) === draft) {
      write(editor.key, '');
      window.dispatchEvent(new CustomEvent(acknowledged, { detail: editor.key }));
    }
    editor.text = '';
    editor.edited = false;
    editor.stale = false;
    refresh();
  }
  const others = editor.keys.filter((k) => k !== slot || editor.stale || !draft);
  function choose(key: string) {
    editor.key = key;
    editor.text = read(key);
    editor.edited = editor.stale = false;
    editor.revision++;
    refresh();
  }
  function alternatives(disabled: boolean, reset: () => void) {
    if (!others.length && !editor.stale) return null;
    return (
      <div role="status" className="mx-3 my-1 max-h-24 shrink-0 overflow-auto text-sm">
        {editor.stale ? '另一页已修改或发送这份草稿。' : '此对话还有其他草稿。'}
        {editor.stale && (
          <button
            type="button"
            className="mx-1 underline"
            disabled={disabled}
            onClick={() => {
              reset();
              setDraft('');
            }}
          >
            清空输入框
          </button>
        )}
        {editor.stale && (
          <button
            type="button"
            className="mx-1 underline"
            disabled={disabled}
            onClick={() => setDraft(draft)}
          >
            保留当前文字
          </button>
        )}
        {others.map((key) => (
          <button
            type="button"
            key={key}
            disabled={disabled}
            className="mx-1 max-w-full truncate underline"
            onClick={() => {
              reset();
              choose(key);
            }}
          >
            切换草稿 · {read(key).slice(0, 40)}
          </button>
        ))}
      </div>
    );
  }
  return { draft, setDraft, clearSubmitted, alternatives, stale: editor.stale, slot };
}
