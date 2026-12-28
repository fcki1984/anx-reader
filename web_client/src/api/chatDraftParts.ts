import { useSyncExternalStore } from 'react';
import type { AiChatMessage, CloudServicesConfig } from './types';

export type DraftReference = { label: string; text: string; pin?: string };
type DraftParts = {
  image?: string;
  references?: DraftReference[];
  quote?: { text: string; cfi?: string };
};

// Paper clips, excerpts and page captures are private to this tab. The slot
// already identifies the library, generation, conversation and any text fork.
// Keep different branches and changed book files separate too.
type Entry = { slot: string; value: DraftParts };
const pending = new Map<string, Entry>();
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
const subscribe = (fn: () => void) => {
  subscribers.add(fn);
  return () => subscribers.delete(fn);
};
function publish() {
  for (const fn of subscribers) fn();
}

export function forgetChatParts(base?: string) {
  if (!base) {
    cleared = ++generation;
    pending.clear();
    deletedAt.clear();
  } else {
    deletedAt.set(base, ++generation);
    for (const [key, { slot }] of pending)
      if (slot === base || slot.startsWith(base + ':')) pending.delete(key);
  }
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
  const slots = new Set<string>();
  for (const { slot } of pending.values()) if (slot === base || slot.startsWith(base + ':')) slots.add(slot);
  return slots;
}

export function moveChatParts(from: string, to: string) {
  for (const [key, entry] of pending) {
    if (entry.slot !== from) continue;
    const [, tip, edition] = JSON.parse(key);
    pending.delete(key);
    pending.set(JSON.stringify([to, tip, edition]), { ...entry, slot: to });
  }
  publish();
}

export function useChatParts(slot: string, tip?: string, edition?: string | null) {
  const key = JSON.stringify([slot, tip, edition]);
  const version = generation;
  const read = () => pending.get(key)?.value ?? empty;
  const value = useSyncExternalStore(subscribe, read);
  function put(next: DraftParts) {
    if (!current(slot, version)) return;
    if (next.image || next.quote || next.references?.length) pending.set(key, { slot, value: next });
    else pending.delete(key);
    publish();
  }
  return {
    key,
    value,
    current: () => current(slot, version),
    update: (patch: Partial<DraftParts>) => put({ ...read(), ...patch }),
    // An acknowledgement may arrive after leaving and reopening this same
    // session. Never clear a newer image or picker result in that editor.
    consumed() {
      if (value === read()) put(empty);
    },
    restore(target: string) {
      const destination = JSON.stringify([target, tip, edition]);
      if (!current(slot, version) || !current(target, version) || !value.image || pending.has(destination))
        return false;
      pending.set(destination, { slot: target, value });
      publish();
      return true;
    },
  };
}

export type ChatParts = ReturnType<typeof useChatParts>;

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
