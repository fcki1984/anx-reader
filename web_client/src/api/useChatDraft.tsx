import {
  chatPartLabel, chatPartSlots, draftBranch, forgetChatParts, moveChatParts, pausedDrafts, stageSearchQuotes,
  updateChatPartText, watchChatParts, type DraftQuote, type useConversationParts,
} from './chatDraftParts';
import type { AiSession } from './types';
import { useEffect, useLayoutEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from './client';
import { cloudState, discardDraft } from './cloudState';
import { forgetSessionSettings } from './sessionChoice';
import { cloudAvailable, connectionEpoch } from './cloudConnection';

const acknowledged = 'anx:chat-draft-consumed';
const rejected = 'anx:chat-draft-rejected';
const discarded = 'anx:chat-draft-deleted';
const sending = new Map<string, { epoch: number }>();
type ConversationParts = ReturnType<typeof useConversationParts>;
// A quote-only draft has no server row. Remember which copy the reader
// opened without changing another browser's selected copy.
const selectedCopies = new WeakMap<object, Map<string, string>>();

// The composer may be closed while its unsaved text is being discarded.
// Its private attachment must not resurrect that text when reopened.
if (typeof window !== 'undefined') window.addEventListener(discardDraft, (event) => {
  updateChatPartText((event as CustomEvent<string>).detail, '');
});

// Both chat entry points address the same cloud draft.
function draftName(session: string, book: string, kind = 'ai') {
  return 'draft.' + JSON.stringify([kind, session, session ? '' : book]);
}

function chatKey(session: string, book: string, kind = 'ai') {
  return libraryStorageKey(draftName(session, book, kind));
}

export function hasNewChatDraft(book: string) {
  return copies(chatKey('', book)).length > 0;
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

function newSlot(base: string) {
  return base + ':' + crypto.getRandomValues(new Uint32Array(4)).join('-');
}

function vacantSlot(base: string) {
  return read(base) || chatPartSlots(base).has(base) || pausedDrafts(base).length || sending.has(base)
    ? newSlot(base) : base;
}

// Never overwrite another editor's draft. A new reading selection also owns
// a separate copy when there is already a question, image or reference here.
export function newSearchDraft(quotes: DraftQuote[]) {
  const slot = vacantSlot(chatKey('', ''));
  if (stageSearchQuotes(slot, quotes)) return slot;
}

export function useChatDraft(session: string, book: string, readingVisit?: object, searchSlot?: string) {
  const visit = useMemo(() => readingVisit ?? {}, [readingVisit]);
  const selected = useMemo(() => {
    const choices = selectedCopies.get(visit) ?? new Map<string, string>();
    selectedCopies.set(visit, choices);
    return choices;
  }, [visit]);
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
    const local = searchSlot && keys.includes(searchSlot) ? searchSlot : selected.get(base);
    // A verified, private-only copy can have no text row. Open the empty
    // slot first. useChatRecovery still checks its edition, branch and model.
    const paused = local && pausedDrafts(local).some((item) =>
      item.book === book && item.text === read(local) && !!item.value);
    const key = local && (keys.includes(local) || paused) ? local :
      suffix && keys.includes(base + suffix) ? base + suffix : (keys[0] ?? base);
    const text = chatPartSlots(base).get(key) ?? read(key);
    return { key, keys, text, edited: false, revision: 0, stale: false, followUpFrom: '', open: false };
  }, [base, epoch, available, selected, searchSlot]);
  useLayoutEffect(() => {
    editor.open = true;
    // Keep an explicit search draft when changing the free conversation's
    // scope rewrites the route. Switching draft copies still takes priority.
    if (searchSlot && editor.key === searchSlot) selected.set(base, searchSlot);
    // Another copy can recover an image without changing this slot's
    // value or producing a cloud event. Refresh the draft picker as well.
    const stop = watchChatParts(() => { if (active()) refresh(); });
    return () => { editor.open = false; stop(); };
  }, [editor]);
  const slot = editor.key;
  const draft = editor.text;
  const revision = editor.revision;
  function refresh() {
    editor.keys = copies(base);
    render();
  }
  function fork() {
    const previous = editor.key;
    editor.key = newSlot(base);
    if (selected.get(base) === previous) selected.set(base, editor.key);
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
    function useSavedCopy(event: Event) {
      if ((event as CustomEvent<string>).detail !== editor.key || !active()) return;
      // Do not immediately fork and resave the text the reader discarded.
      // Keep any pending image separate from another browser's text.
      if (read(editor.key) && chatPartSlots(base).has(editor.key)) {
        fork();
      }
      editor.text = read(editor.key);
      editor.revision++;
      editor.edited = editor.stale = false;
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
    window.addEventListener(discardDraft, useSavedCopy);
    window.addEventListener(discarded, deleted);
    window.addEventListener(rejected, restore);
    window.addEventListener(acknowledged, consumed);
    window.addEventListener('anx:cloud-state', changed);
    return () => {
      window.removeEventListener(discardDraft, useSavedCopy);
      window.removeEventListener(discarded, deleted);
      window.removeEventListener(rejected, restore);
      window.removeEventListener(acknowledged, consumed);
      window.removeEventListener('anx:cloud-state', changed);
    };
  }, [editor]);
  function clearChoice(key: string) {
    if (key !== base && cloudState.getItem(choice) === key.slice(base.length)) cloudState.removeItem(choice);
  }
  function here(parts: ConversationParts) {
    // Reconciliation can fork an old private copy in this render's first
    // effect. Starting a new passage still needs the branch we just opened.
    return editor.open && active() && !!book && parts.book === book && parts.slot === slot &&
      parts.selectionActive() && parts.current();
  }
  function canAdd(parts: ConversationParts) {
    return here(parts) && editor.key === slot && !editor.stale && read(slot) === editor.text &&
      sending.get(slot)?.epoch !== epoch && sending.get(editor.followUpFrom)?.epoch !== epoch;
  }
  function appendSelection(parts: ConversationParts, quote: DraftQuote | DraftQuote[]) {
    return canAdd(parts) && parts.appendSelection(visit, quote);
  }
  // An old selection stays private to its visit until the reader explicitly
  // chooses this draft and asks to continue collecting passages in it.
  function resumeSelection(parts: ConversationParts) {
    if (!canAdd(parts) || !parts.resumeSelection(visit)) return false;
    selected.set(base, slot);
    return true;
  }
  function startSelection(parts: ConversationParts, quote: DraftQuote | DraftQuote[]) {
    if (!here(parts)) return false;
    const target = vacantSlot(base);
    if (!parts.placeSelection(visit, target, parts.branch, quote)) return false;
    selected.set(base, target);
    editor.key = target;
    editor.text = editor.followUpFrom = '';
    editor.edited = editor.stale = false;
    editor.revision++;
    refresh();
    return true;
  }
  // Called only by an explicit same-book session choice, before switching
  // the panel. Queue the destination first and clear only our exact text.
  function moveSelection(parts: ConversationParts, session?: AiSession) {
    if (!here(parts) || slot !== editor.key || !parts.value.quote ||
        sending.get(editor.key)?.epoch === epoch ||
        sending.get(editor.followUpFrom)?.epoch === epoch ||
        (session && (!session.id || session.bookKey !== book || session.archived || session.readOnly))) return false;
    const destination = chatKey(session?.id ?? '', book);
    if (destination === base) return false;
    const target = vacantSlot(destination);
    const branch = session && draftBranch(session.messages, session.activeTip);
    if (!parts.placeSelection(visit, target, branch)) return false;
    const source = editor.key;
    selected.set(destination, target);
    selected.delete(base);
    write(target, editor.text);
    if (read(source) === editor.text) {
      write(source, '');
      clearChoice(source);
    }
    editor.text = read(source);
    editor.followUpFrom = '';
    editor.edited = editor.stale = false;
    editor.revision++;
    refresh();
    return true;
  }
  // A later keystroke can reach the cloud before the question POST.
  // Reserve its original copy through preflight and acceptance, even if
  // this tab closes the panel and opens the same draft elsewhere.
  function beginSubmission() {
    if (!active() || (!draft && !chatPartSlots(base).has(slot))) return;
    const token = { epoch };
    sending.set(slot, token);
    return () => {
      if (sending.get(slot) === token) sending.delete(slot);
    };
  }
  function setDraft(text: string) {
    if (!active()) return;
    const conflict = read(editor.key) !== editor.text;
    if (sending.get(editor.key)?.epoch === epoch) {
      editor.followUpFrom = editor.key;
      fork();
    } else if (conflict) fork();
    editor.text = text;
    editor.edited = true;
    editor.stale = false;
    editor.revision++;
    write(editor.key, text);
    if (!text) clearChoice(editor.key);
    if (conflict || !text || !editor.keys.includes(editor.key)) refresh();
    else render();
  }
  // Use the unmodified text of this exact copy. The question can also
  // contain quotations or references that never belonged to its draft.
  const submittedDraft = draft
    ? { key: draftName(session, book) + slot.slice(base.length), previous: draft }
    : undefined;
  function clearSubmitted(id: string, continuing = true, draftConsumed = false) {
    if (!active()) return;
    const followUp = editor.followUpFrom === slot;
    // A second passage can already occupy its own slot. A confirmed server
    // deletion belongs only to the unchanged copy used by the earlier send.
    const consumedOtherCopy = draftConsumed && editor.key !== slot;
    if (read(slot) === draft && (editor.revision === revision || followUp || consumedOtherCopy)) {
      if (draftConsumed) {
        cloudState.acceptRemoval(slot, draft);
        // Keep a later attachment without reviving its already sent question.
        updateChatPartText(slot, '', draft);
      } else write(slot, '');
      clearChoice(slot);
      window.dispatchEvent(new CustomEvent(acknowledged, { detail: slot }));
    }
    // Move only this editor's follow-up after the new thread exists.
    if (editor.revision !== revision) {
      if (continuing && !session && (slot === editor.key || followUp) && editor.edited && editor.text) {
        const target = chatKey(id, '');
        if (!read(target) && read(editor.key) === editor.text) {
          write(target, editor.text);
          write(editor.key, '');
        }
      }
      refresh();
      return;
    }
    // A concurrent edit can have moved the submitted attachment to a fork.
    if (editor.key !== slot && read(editor.key) === draft) {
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
    if (selected.has(base)) selected.set(base, key);
    if (key !== base && read(key)) cloudState.setItem(choice, key.slice(base.length));
    else if (cloudState.getItem(choice) !== null) cloudState.removeItem(choice);
    editor.key = key;
    editor.followUpFrom = '';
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
            切换草稿 · {read(key).slice(0, 40) || chatPartLabel(key, visit)}
          </button>
        ))}
      </div>
    );
  }
  return {
    draft, setDraft, submittedDraft, beginSubmission, clearSubmitted, restoreRejected,
    startSelection, appendSelection, resumeSelection, moveSelection, alternatives, stale: editor.stale, slot,
  };
}
