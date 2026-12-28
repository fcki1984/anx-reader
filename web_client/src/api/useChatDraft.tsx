import { chatPartSlots, forgetChatParts, moveChatParts } from './chatDraftParts';
import { useEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from './client';
import { storageWarning } from './readingOutbox';

const acknowledged = 'anx:chat-draft-consumed';
const rejected = 'anx:chat-draft-rejected';
const discarded = 'anx:chat-draft-deleted';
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
  const slots = chatPartSlots(base);
  const keys = new Set([base, ...slots, ...unsaved.keys()]);
  try {
    for (const key of Object.keys(localStorage)) keys.add(key);
  } catch {}
  return [...keys].filter(
    (key) => (key === base || key.startsWith(base + ':')) && (slots.has(key) || read(key)),
  );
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

export function deleteChatDrafts(ids: string[]) {
  for (const id of ids) {
    if (!id) continue;
    const base = primary(id, '');
    forgetChatParts(base);
    for (const key of copies(base)) write(key, '');
    // The deleting tab may already have removed the stored text. Clear
    // stale editors in this window even if there are no remaining copies.
    window.dispatchEvent(new CustomEvent(discarded, { detail: base }));
    try {
      sessionStorage.removeItem(base);
      localStorage.removeItem(libraryStorageKey('localChatPins.' + id));
    } catch {}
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
      if (editor.keys.includes(editor.key)) sessionStorage.setItem(base, editor.key);
      else if (editor.key === base || sessionStorage.getItem(base) === editor.key)
        sessionStorage.removeItem(base);
    } catch {}
    render();
  }
  function fork() {
    const previous = editor.key;
    editor.key = base + ':' + crypto.getRandomValues(new Uint32Array(4)).join('-');
    moveChatParts(previous, editor.key);
  }
  useEffect(() => {
    function changed(e: StorageEvent) {
      if (e.key && e.key !== base && !e.key.startsWith(base + ':')) return;
      if (read(editor.key) !== editor.text) {
        if ((editor.edited && editor.text && read(editor.key)) || chatPartSlots(base).has(editor.key)) {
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
    function restore(event: Event) {
      if ((event as CustomEvent<string>).detail !== editor.key || editor.text || editor.stale) return;
      editor.text = read(editor.key);
      refresh();
    }
    function deleted(event: Event) {
      if ((event as CustomEvent<string>).detail !== base) return;
      editor.text = '';
      editor.key = base;
      editor.revision++;
      editor.edited = editor.stale = false;
      refresh();
    }
    window.addEventListener(discarded, deleted);
    window.addEventListener(rejected, restore);
    window.addEventListener(acknowledged, consumed);
    window.addEventListener('storage', changed);
    return () => {
      window.removeEventListener(discarded, deleted);
      window.removeEventListener(rejected, restore);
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
  // The model can reject the image after the question was committed. Do
  // not replace a follow-up that the reader already started in the meantime.
  function restoreRejected(id: string, restoreParts: (slot: string) => boolean) {
    if (primary(session, book) !== base || editor.revision !== revision) return false;
    const target = session ? slot : primary(id, '');
    if (read(target) || !restoreParts(target)) return false;
    if (draft) write(target, draft);
    window.dispatchEvent(new CustomEvent(rejected, { detail: target }));
    return true;
  }
  const others = editor.keys.filter((k) => k !== slot || editor.stale || (!draft && read(k)));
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
            切换草稿 · {read(key).slice(0, 40) || '附图或引用'}
          </button>
        ))}
      </div>
    );
  }
  return { draft, setDraft, clearSubmitted, restoreRejected, alternatives, stale: editor.stale, slot };
}
