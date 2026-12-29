import { chatPartSlots, forgetChatParts, moveChatParts, updateChatPartText } from './chatDraftParts';
import { useEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from './client';
import { cloudState } from './cloudState';
import { forgetSessionSettings } from './sessionChoice';
import { cloudAvailable, connectionEpoch } from './cloudConnection';

const acknowledged = 'anx:chat-draft-consumed';
const rejected = 'anx:chat-draft-rejected';
const discarded = 'anx:chat-draft-deleted';

// Both chat entry points address the same cloud draft.
function chatKey(session: string, book: string, kind = 'ai') {
  return libraryStorageKey('draft.' + JSON.stringify([kind, session, session ? '' : book]));
}

function read(key: string) {
  return cloudState.getItem(key) ?? '';
}

function copies(base: string) {
  // Prefer a pending attachment from this page when reopening a conversation.
  const slots = chatPartSlots(base);
  const keys = new Set([...slots.keys(), base, ...cloudState.keys()]);
  return [...keys].filter(
    (key) => (key === base || key.startsWith(base + ':')) && (slots.has(key) || read(key)),
  );
}

function write(key: string, text: string) {
  if (text) cloudState.setItem(key, text);
  else if (cloudState.getItem(key) !== null) cloudState.removeItem(key);
  updateChatPartText(key, text);
}

export function deleteChatDrafts(ids: string[]) {
  if (!cloudAvailable()) return;
  for (const id of ids) {
    if (!id) continue;
    const base = chatKey(id, '');
    forgetChatParts(base);
    for (const key of copies(base)) write(key, '');
    // The deleting tab may already have removed the stored text. Clear
    // stale editors in this window even if there are no remaining copies.
    window.dispatchEvent(new CustomEvent(discarded, { detail: base }));
    cloudState.removeItem(chatKey(id, '', 'ai-choice'));
  }
  forgetSessionSettings(ids);
}

// Never overwrite another editor's draft. Create a second slot only if the
// stored text changed underneath this editor. Reopening offers both versions.
export function useChatDraft(session: string, book: string) {
  const base = chatKey(session, book);
  const choice = chatKey(session, book, 'ai-choice');
  const epoch = connectionEpoch();
  const available = cloudAvailable();
  const active = () =>
    available && cloudAvailable() && connectionEpoch() === epoch && chatKey(session, book) === base;
  const [, render] = useReducer((n) => n + 1, 0);
  const editor = useMemo(() => {
    const keys = copies(base);
    const suffix = cloudState.getItem(choice);
    const key = suffix && keys.includes(base + suffix) ? base + suffix : (keys[0] ?? base);
    const text = chatPartSlots(base).get(key) ?? read(key);
    return { key, keys, text, edited: false, revision: 0, stale: false };
  }, [base, epoch, available]);
  const slot = editor.key;
  const draft = editor.text;
  const revision = editor.revision;
  function refresh() {
    editor.keys = copies(base);
    render();
  }
  function fork() {
    const previous = editor.key;
    editor.key = base + ':' + crypto.getRandomValues(new Uint32Array(4)).join('-');
    moveChatParts(previous, editor.key);
  }
  function reconcile() {
    if (!active()) return;
    const current = read(editor.key);
    editor.stale = false;
    if (current !== editor.text) {
      if ((editor.edited && editor.text && current) || chatPartSlots(base).has(editor.key)) {
        // Never put another browser's text under a pending picture or quote.
        fork();
        write(editor.key, editor.text);
      } else if (editor.text) {
        editor.stale = true;
      } else {
        editor.text = current;
        editor.edited = editor.stale = false;
      }
    }
    refresh();
  }
  useEffect(() => {
    if (read(editor.key) !== editor.text) reconcile();
    function changed(event: Event) {
      const keys = (event as CustomEvent<string[]>).detail;
      if (keys.some((key) => key === base || key.startsWith(base + ':'))) reconcile();
    }
    // A pending write may finish after closing and reopening this composer.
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
    window.addEventListener('anx:cloud-state', changed);
    return () => {
      window.removeEventListener(discarded, deleted);
      window.removeEventListener(rejected, restore);
      window.removeEventListener(acknowledged, consumed);
      window.removeEventListener('anx:cloud-state', changed);
    };
  }, [editor]);
  function clearChoice(key: string) {
    if (key !== base && cloudState.getItem(choice) === key.slice(base.length)) cloudState.removeItem(choice);
  }
  function setDraft(text: string) {
    if (!active()) return;
    const conflict = read(editor.key) !== editor.text;
    if (conflict) fork();
    editor.text = text;
    editor.edited = true;
    editor.stale = false;
    editor.revision++;
    write(editor.key, text);
    if (!text) clearChoice(editor.key);
    if (conflict || !text || !editor.keys.includes(editor.key)) refresh();
    else render();
  }
  function clearSubmitted(id: string, continuing = true) {
    if (!active()) return;
    // During the first write the reader may already be typing a follow-up.
    // Move only this editor's new text, only after the new thread exists.
    if (editor.revision !== revision) {
      if (continuing && !session && slot === editor.key && editor.edited && editor.text) {
        const target = chatKey(id, '');
        if (!read(target) && read(editor.key) === editor.text) {
          write(target, editor.text);
          write(editor.key, '');
        }
      }
      return;
    }
    if (read(editor.key) === draft) {
      write(editor.key, '');
      clearChoice(editor.key);
      window.dispatchEvent(new CustomEvent(acknowledged, { detail: editor.key }));
    }
    editor.text = read(editor.key);
    editor.edited = false;
    editor.stale = false;
    refresh();
  }
  // The model can reject the image after the question was committed. Do
  // not replace a follow-up that the reader already started in the meantime.
  function restoreRejected(id: string, restoreParts: (slot: string) => boolean) {
    if (!active() || editor.revision !== revision) return false;
    const target = session ? editor.key : chatKey(id, '');
    if (read(target) || !restoreParts(target)) return false;
    if (draft) write(target, draft);
    window.dispatchEvent(new CustomEvent(rejected, { detail: target }));
    return true;
  }
  const others = editor.keys.filter((k) => k !== slot || editor.stale || (!draft && read(k)));
  function choose(key: string) {
    if (!active()) return;
    if (key !== base && read(key)) cloudState.setItem(choice, key.slice(base.length));
    else if (cloudState.getItem(choice) !== null) cloudState.removeItem(choice);
    editor.key = key;
    editor.text = chatPartSlots(base).get(key) ?? read(key);
    editor.edited = editor.stale = false;
    editor.revision++;
    reconcile();
  }
  function alternatives(disabled: boolean, reset: () => void) {
    if (!others.length && !editor.stale) return null;
    return (
      <div role="status" className="mx-3 my-1 max-h-24 shrink-0 overflow-auto text-sm">
        {editor.stale ? '其他窗口已修改或发送这份草稿。' : '此对话还有其他草稿。'}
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
