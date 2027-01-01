import { useLayoutEffect, useMemo, useState, useSyncExternalStore } from 'react';
import { cloudState } from './cloudState';
import type { AiChatMessage, AiTurn, ChatSelection, CloudServicesConfig } from './types';

export type DraftReference = { label: string; text: string; pin?: string };
export type DraftQuote = {
  source?: ChatSelection;
  fromSearch?: boolean;
  text: string;
  cfi?: string;
  chapter?: string;
  href?: string;
  currentCfi?: string;
};
type DraftParts = {
  image?: string;
  references?: DraftReference[];
  quote?: DraftQuote | DraftQuote[];
};

// Paper clips, excerpts and page captures are private to this tab. The slot
// already identifies the library, generation, conversation and any text fork.
// Keep different branches and changed book files separate too.
// Keep the text seen alongside an attachment. Another browser can replace
// the draft while this conversation is closed.
type DraftOrigin = {
  book: string;
  edition?: string | null;
  branch?: string;
  leaf?: string;
  target: string;
};
type Entry = { slot: string; value: DraftParts; text: string; origin?: DraftOrigin };
const pending = new Map<string, Entry>();
// Only an explicit “Ask AI” selection belongs to this reading visit. Keep
// that association out of cloud drafts, references and outgoing messages.
const selectedIn = new WeakMap<DraftQuote | DraftQuote[], object>();
function passages(quote: DraftParts['quote']): DraftQuote[] {
  return Array.isArray(quote) ? quote : quote ? [quote] : [];
}
const empty: DraftParts = {};
const subscribers = new Set<() => void>();
let generation = 0;
let cleared = 0;
const deletedAt = new Map<string, number>();
function current(slot: string, version: number) {
  if (version < cleared) return false;
  for (const [base, removed] of deletedAt)
    if (removed > version && (slot === base || slot.startsWith(base + ':'))) return false;
  return true;
}
export function watchChatParts(fn: () => void) {
  subscribers.add(fn);
  return () => { subscribers.delete(fn); };
}
function publish() {
  for (const fn of subscribers) fn();
}

type PausedDraft = DraftOrigin & {
  slot: string;
  text: string;
  value?: DraftParts;
  page?: number;
  otherBooks?: import('../components/OtherBookTools').OtherBook[];
  resend?: string;
};
// Unsent attachments stay in the document only. Pause first isolates them
// from all editors and invalidates callbacks from the old visit. A new /me
// must match before a freshly loaded conversation can claim its draft.
const composers = new Set<() => PausedDraft | undefined>();
const dispatched = new WeakSet<object>();
const suspended = new Map<string, PausedDraft>();
let owner = '';
let verified = false;
export function watchComposer(snapshot: () => PausedDraft | undefined) {
  composers.add(snapshot);
  return () => { composers.delete(snapshot); };
}
export function markDispatched(...items: (object | undefined)[]) {
  for (const item of items) if (item) dispatched.add(item);
  return () => { for (const item of items) if (item) dispatched.delete(item); };
}
export function wasDispatched(item?: object) {
  return !!item && dispatched.has(item);
}
function withoutQuote({ image, references }: DraftParts) {
  return image || references?.length ? { image, references } : undefined;
}
// A picker may deliver a new attachment after dispatch. The wrapper is new,
// but its already submitted passage must not come back with the new image.
export function recoverableParts(value?: DraftParts) {
  if (!value || wasDispatched(value)) return;
  return wasDispatched(value.quote) ? withoutQuote(value) : value;
}
export function pauseChatParts(identity?: string) {
  if (identity) {
    if (owner !== identity) suspended.clear();
    owner = identity;
    verified = false;
    // Closed conversations can also hold private images and quotes.
    for (const [key, { slot, value, text, origin }] of pending) {
      const unsent = recoverableParts(value);
      if (origin && unsent) suspended.set(key, { ...origin, slot, value: unsent, text });
    }
    for (const snapshot of composers) {
      const draft = snapshot();
      if (draft) suspended.set(JSON.stringify([draft.slot, draft.branch, draft.edition]), draft);
    }
  } else if (verified) {
    suspended.clear();
    owner = '';
    verified = false;
  }
  // A recheck can end the old visit a second time before /me returns.
  // Keep the isolated copy locked until that check or an explicit logout.
  clearPending();
}
export function verifyChatParts(identity: string) {
  if (owner !== identity) {
    suspended.clear();
    owner = '';
  }
  verified = owner === identity;
}
export function pausedDrafts(slot: string) {
  return verified ? Array.from(suspended.values()).filter(draft => draft.slot === slot) : [];
}
export function releasePausedDraft(draft: PausedDraft) {
  const key = JSON.stringify([draft.slot, draft.branch, draft.edition]);
  return suspended.get(key) === draft && suspended.delete(key);
}
function clearPending() {
  cleared = ++generation;
  pending.clear();
  deletedAt.clear();
  composers.clear();
  publish();
}
export function forgetChatParts(base?: string) {
  if (!base) {
    suspended.clear();
    owner = '';
    verified = false;
    clearPending();
    return;
  }
  deletedAt.set(base, ++generation);
  for (const [key, { slot }] of pending)
    if (slot === base || slot.startsWith(base + ':')) pending.delete(key);
  for (const [key, { slot }] of suspended)
    if (slot === base || slot.startsWith(base + ':')) suspended.delete(key);
  publish();
}

// The default branch can change when a different device regenerates a reply.
// Use a sibling's message ID so that continuing on the same path keeps its
// attachments, and an unrelated sibling never inherits them.
export function draftBranch(messages: AiChatMessage[], tip?: number) {
  let index = tip ?? messages.length - 1;
  while (index >= 0 && index < messages.length) {
    const message = messages[index];
    const parent = message.parent ?? index - 1;
    if (parent < -1 || parent >= index) break;
    for (let child = parent + 1; child < index; child++) {
      if ((messages[child].parent ?? child - 1) === parent) return message.id;
    }
    index = parent;
  }
}

export function chatPartSlots(base: string) {
  const slots = new Map<string, string>();
  for (const { slot, text } of pending.values())
    if (slot === base || slot.startsWith(base + ':')) slots.set(slot, text);
  return slots;
}

export function chatPartLabel(slot: string, visit: object) {
  for (const { slot: key, value: { quote } } of pending.values()) {
    if (key === slot && quote && selectedIn.get(quote) === visit) {
      const items = passages(quote);
      return (items.length > 1 ? items.length + ' 段选文 · ' : '选文 · ') + items[0].text.slice(0, 40);
    }
  }
  return '附图或引用';
}

export function updateChatPartText(slot: string, text: string, previous?: string) {
  for (const entry of pending.values())
    if (entry.slot === slot && (previous === undefined || entry.text === previous)) entry.text = text;
}

export function moveChatParts(from: string, to: string) {
  for (const [key, entry] of pending) {
    if (entry.slot !== from) continue;
    const [, tip, edition] = JSON.parse(key);
    pending.delete(key);
    entry.slot = to;
    pending.set(JSON.stringify([to, tip, edition]), entry);
  }
  publish();
}

// Never put the selected passages in a URL or history.state. A new search
// opens its own private copy even when the previous free draft is still busy.
export function stageSearchQuotes(slot: string, quotes: DraftQuote[]) {
  const key = JSON.stringify([slot, undefined, undefined]);
  if (!quotes.length || pending.has(key) || cloudState.getItem(slot)) return false;
  pending.set(key, { slot, value: { quote: quotes }, text: '' });
  publish();
  return true;
}

export function useChatParts(slot: string, tip?: string, edition?: string | null) {
  const key = JSON.stringify([slot, tip, edition]);
  const version = generation;
  const read = () => pending.get(key)?.value ?? empty;
  const value = useSyncExternalStore(watchChatParts, read);
  const submitted = pending.get(key);
  const quotes = passages(value.quote);
  const selectedVisit = value.quote && selectedIn.get(value.quote);
  function put(next: DraftParts) {
    if (!current(slot, version)) return;
    const previous = read().quote;
    if (previous && next.quote !== previous) selectedIn.delete(previous);
    if (next.image || next.quote || next.references?.length)
      pending.set(key, { slot, value: next, text: cloudState.getItem(slot) ?? '' });
    else pending.delete(key);
    publish();
  }
  // The quote (or group) is the identity checked by dispatch, recovery
  // and late receipts. Never mutate the group used by an earlier request.
  function canEditQuotes() {
    return current(slot, version) && !!value.quote && pending.get(key) === submitted &&
      !wasDispatched(value) && !wasDispatched(value.quote);
  }
  function replaceQuotes(items: DraftQuote[]) {
    if (!canEditQuotes()) return false;
    const owner = value.quote && selectedIn.get(value.quote);
    const quote = items.length > 1 ? items : items[0];
    if (owner && quote) selectedIn.set(quote, owner);
    put({ ...value, quote });
    return true;
  }
  return {
    key,
    value,
    quotes,
    appendSelection(visit: object, incoming: DraftQuote | DraftQuote[]) {
      if (!value.quote || selectedIn.get(value.quote) !== visit) return false;
      const next = [...quotes];
      for (const item of passages(incoming)) {
        if (!item.text.trim()) return false;
        if (!item.cfi || !next.some(q => q.cfi === item.cfi && q.text === item.text)) next.push({ ...item });
      }
      return next.length === quotes.length ? canEditQuotes() : replaceQuotes(next);
    },
    resumeSelection(visit: object) {
      if (!value.quote || !canEditQuotes()) return false;
      selectedIn.set(value.quote, visit);
      return true;
    },
    removeQuote(index: number) {
      return replaceQuotes(quotes.filter((_, i) => i !== index));
    },
    privateDraft: value === empty ? undefined : value,
    rememberOrigin(origin?: DraftOrigin) {
      if (submitted && submitted === pending.get(key)) submitted.origin = origin;
    },
    // A copy with only a picture or passage has no row in cloud state.
    // Reopen its slot only after this exact conversation has been verified.
    // Permissions, page captures and retries need their own active checks.
    recoverCopies(origin: DraftOrigin) {
      if (!verified || !current(slot, version)) return;
      const base = slot.replace(/:\d+-\d+-\d+-\d+$/, '');
      let restored = false;
      for (const [key, saved] of suspended) {
        if (saved.slot === slot || (saved.slot !== base && !saved.slot.startsWith(base + ':'))) continue;
        if (!saved.value || saved.resend || saved.page || saved.otherBooks?.length || pending.has(key)) continue;
        if (saved.book !== origin.book || saved.edition !== origin.edition || saved.target !== origin.target ||
            saved.branch !== origin.branch || saved.leaf !== origin.leaf ||
            saved.text !== (cloudState.getItem(saved.slot) ?? '')) continue;
        suspended.delete(key);
        pending.set(key, { slot: saved.slot, value: saved.value, text: saved.text, origin });
        restored = true;
      }
      if (restored) publish();
    },
    current: () => current(slot, version),
    currentEntry: () => pending.get(key) === submitted,
    update: (patch: Partial<DraftParts>) => put({ ...read(), ...patch }),
    // Start in an empty slot, or move just this selection to a different
    // conversation. Images and citations added later remain at the source.
    placeSelection(visit: object, target: string, branch?: string, incoming?: DraftQuote | DraftQuote[]) {
      if (!current(slot, version) || !current(target, version)) return false;
      const destination = JSON.stringify([target, branch, edition]);
      if (pending.has(destination)) return false;
      const quote = incoming ? (Array.isArray(incoming) ? incoming.map(q => ({ ...q })) : { ...incoming })
        : submitted?.value.quote;
      if (!quote || !passages(quote).length || passages(quote).some(q => !q.text.trim())) return false;
      if (!incoming) {
        if (!submitted || pending.get(key) !== submitted || selectedIn.get(quote) !== visit ||
            wasDispatched(submitted.value) || wasDispatched(quote)) return false;
        const extras = withoutQuote(submitted.value);
        if (extras) pending.set(key, { ...submitted, value: extras, text: '' });
        else pending.delete(key);
      }
      selectedIn.set(quote, visit);
      pending.set(destination, { slot: target, value: { quote }, text: incoming ? '' : submitted!.text });
      publish();
      return true;
    },
    // A regenerated answer can be a new sibling. Transfer the exact, still
    // unsubmitted entry once. Never copy into a pre-existing branch draft.
    moveToBranch(branch?: string) {
      if (!submitted || branch === tip || !current(slot, version) || pending.get(key) !== submitted) return;
      const destination = JSON.stringify([slot, branch, edition]);
      if (pending.has(destination)) return;
      pending.delete(key);
      pending.set(destination, submitted);
      publish();
    },
    // An acknowledgement may arrive after leaving and reopening this same
    // session. Never clear a newer image or picker result in that editor.
    consumed() {
      if (!submitted || !current(slot, version)) return;
      // A concurrent edit can move this very attachment to another draft.
      const destination = JSON.stringify([submitted.slot, tip, edition]);
      const latest = pending.get(destination);
      const { quote } = submitted.value;
      if (latest !== submitted) {
        if (!quote || latest?.value.quote !== quote || !selectedIn.has(quote)) return;
        const extras = withoutQuote(latest.value);
        if (extras) pending.set(destination, { ...latest, value: extras });
        else pending.delete(destination);
      } else pending.delete(destination);
      if (quote) selectedIn.delete(quote);
      publish();
    },
    restore(target: string) {
      const destination = JSON.stringify([target, tip, edition]);
      if (!current(slot, version) || !current(target, version) || !value.image || pending.has(destination))
        return false;
      // Restoration after a rejected image starts a new editable draft.
      // Keep the original group's dispatch marker on the submitted request.
      const quote = Array.isArray(value.quote) ? [...value.quote] : value.quote && { ...value.quote };
      if (quote && selectedVisit) selectedIn.set(quote, selectedVisit);
      pending.set(destination, { slot: target, value: { ...value, quote }, text: cloudState.getItem(target) ?? '' });
      publish();
      return true;
    },
  };
}

export type ChatParts = ReturnType<typeof useChatParts>;

// A tip identifies a point in history, not the next draft. Follow a locally
// initiated resend only when its own accepted edit or new answer appears.
// Explicit branch switches change reset, as do remote branch replacements.
export function useConversationParts(
  slot: string, book: string, edition: string | null | undefined, reset: number,
  messages: AiChatMessage[], tip: number | undefined, turns: AiTurn[],
) {
  const scope = JSON.stringify([slot, book, edition, reset]);
  const branch = draftBranch(messages, tip);
  const parts = useChatParts(slot, branch, edition);
  // A stale menu callback must not move a quote from a closed editor or a
  // different branch. Late send receipts still use their original slot.
  const editor = useMemo(() => ({ open: false }), [scope, branch]);
  useLayoutEffect(() => {
    editor.open = true;
    return () => { editor.open = false; };
  }, [editor]);
  const [following, follow] = useState<{
    scope: string; submissionId: string; target?: string; move: ChatParts['moveToBranch'];
  }>();
  const leaf = messages[tip ?? messages.length - 1]?.id;
  const receipt = following && turns.find(t => t.submissionId === following.submissionId);
  const target = following?.target ?? receipt?.messageId;
  useLayoutEffect(() => {
    if (!following) return;
    if (following.scope !== scope || (!target && receipt && receipt.status !== 'running')) follow(undefined);
    else if (target && (target === leaf || target === branch)) {
      following.move(branch);
      follow(undefined);
    }
  }, [scope, following, receipt, target, leaf, branch]);
  return {
    ...parts,
    draftScope: scope,
    selectionActive: () => editor.open,
    slot, book, edition, branch, leaf,
    followResend(submissionId: string, target?: string) {
      if (parts.value !== empty) follow({ scope, submissionId, target, move: parts.moveToBranch });
    },
  };
}

// Keep in sync with native ChatImageTarget. Unknown names can be private
// aliases. Do not select a different provider on the reader's behalf.
const textOnly =
  /^(?:openai\/)?(?:gpt-3\.5-turbo(?:-.*)?|gpt-4(?:-0314|-0613|-32k(?:-\d+)?|-1106-preview|-0125-preview|-turbo-preview)?|text-embedding-.*|o1-(?:mini|preview)(?:-.*)?|o3-mini(?:-.*)?)$/i;
export function imageModelIssue(
  options: { providerId?: string; model?: string },
  config?: CloudServicesConfig,
) {
  const ai = config?.ai;
  const route = options.providerId
    ? ai?.providers.find((provider) => provider.id === options.providerId)
    : ai?.scenes
      ? ai.scenes.chat
      : ai?.providers.find((provider) => provider.id === ai.activeProviderId);
  const model = options.model?.trim() || route?.model?.trim();
  const provider = ai?.providers.find((candidate) => candidate.id === route?.id);
  if (
    !model ||
    !provider ||
    provider.available === false ||
    provider.enabled === false ||
    (model !== provider.model && !provider.models?.includes(model))
  )
    return '请先选择支持图片的对话模型。输入和附图已保留。';
  if (textOnly.test(model)) return '当前模型无法处理图片，请切换到支持图片的模型后重试。';
}
