import { api, authChangeKey, libraryChangeEvent, libraryStorageKey, requestJson } from './client';
import type { AiChatMessage, AiSession } from './types';
import { requireScene, sceneEnabled } from './scenePermissions';

export const compressionDefaults = {
  enabled: false,
  route: '',
  target: '',
  useConversation: false,
  effort: 'auto',
  trigger: 90,
  release: 37.5,
  recent: 6,
  output: 8192,
  material: 60000,
  batch: 8,
  retries: 2,
  timeout: 600,
  concurrency: 1,
  recall: false,
  template: '',
};
export type CompressionOptions = typeof compressionDefaults;
const key = () => libraryStorageKey('autoCompact-v1');

export function compressionOptions(): CompressionOptions {
  try {
    const data = JSON.parse(localStorage.getItem(key()) ?? '{}');
    return {
      ...compressionDefaults,
      ...data,
      enabled: data?.enabled === true,
      recall: data?.recall === true,
      useConversation: data?.useConversation === true,
    };
  } catch {
    return { ...compressionDefaults };
  }
}
export function saveCompression(options: CompressionOptions) {
  localStorage.setItem(key(), JSON.stringify(options));
  cancelCompression();
}

export type CompressionModel = {
  // Missing keeps older libraries' explicit browser settings. False marks a
  // stopped or unavailable shared model and must never fall back to chat.
  followDefault?: boolean;
  providerId?: string;
  model?: string;
  configRevision?: number;
  rebuild?: boolean;
};
type Checkpoint = NonNullable<AiSession['contextSummary']>;
type Completed = {
  revision: number;
  messageId: string;
  scope: string;
  checkpoint: Checkpoint;
  valid: () => boolean;
};
const prepared = new Map<string, Completed>();
const recalled = new Map<string, { scope: string; messageId: string; ids: string[][] }>();
const active = new Map<string, { cancel: () => void; automatic: boolean; valid: () => boolean }>();
const failed = new Map<string, { revision: number; messageId: string }>();
const generations = new Map<string, number>();
const sessionKey = (id: string) => libraryStorageKey('autoCompact-session-v1.' + id);
const listeners = new Set<() => void>();
let version = 0;
const changed = () => {
  version++;
  listeners.forEach((listen) => listen());
};
export const compressionVersion = () => version;
export function watchCompression(listen: () => void) {
  watch();
  listeners.add(listen);
  return () => {
    listeners.delete(listen);
  };
}
function sessionStamp(id: string) {
  try {
    return localStorage.getItem(sessionKey(id)) ?? '';
  } catch {
    return '';
  }
}
export function compressionPaused(id: string) {
  return sessionStamp(id).startsWith('paused.');
}
export function compressionStatus(session: AiSession, tip?: number) {
  const failure = failed.get(session.id);
  const task = active.get(session.id);
  return {
    automatic: task?.automatic === true,
    manual: task?.automatic === false,
    failed:
      !!failure &&
      failure.revision === session.revision &&
      failure.messageId === session.messages[tip ?? session.messages.length - 1]?.id,
  };
}
// No transcript or summary in storage. Check the stamp again before using
// a result, even if a different tab's storage event hasn't run here yet.
export function compressionGuard(id: string) {
  const scope = key(),
    start = epoch,
    generation = generations.get(id),
    stamp = sessionStamp(id),
    settings = JSON.stringify(compressionOptions());
  return () =>
    scope === key() &&
    start === epoch &&
    generations.get(id) === generation &&
    stamp === sessionStamp(id) &&
    settings === JSON.stringify(compressionOptions());
}
export function resetSessionCompression(id: string, paused?: boolean) {
  const token = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
  const state = (paused ?? compressionPaused(id)) ? 'paused.' : 'active.';
  localStorage.setItem(sessionKey(id), state + (paused == null ? 'clear.' : 'toggle.') + token);
  cancelSessionCompression(id, paused == null);
}
let epoch = 0;
let watching = false;
function watch() {
  if (watching) return;
  watching = true;
  window.addEventListener(libraryChangeEvent, cancelCompression);
  window.addEventListener('pagehide', cancelCompression);
  window.addEventListener('storage', (event) => {
    if (!event.key || event.key === key() || event.key === authChangeKey) return cancelCompression();
    if (!event.key.startsWith('["autoCompact-session-v1.')) return;
    let id: string;
    try {
      id = JSON.parse(event.key)[0].slice('autoCompact-session-v1.'.length);
    } catch {
      return;
    }
    if (event.key !== sessionKey(id)) return;
    const task = active.get(id),
      checkpoint = prepared.get(id);
    if (task && !task.valid()) {
      task.cancel();
      active.delete(id);
    }
    if (checkpoint && !checkpoint.valid()) prepared.delete(id);
    if (event.newValue?.includes('.clear.')) recalled.delete(id);
    failed.delete(id);
    changed();
  });
}

export function cancelCompression() {
  epoch++;
  for (const job of active.values()) job.cancel();
  active.clear();
  prepared.clear();
  recalled.clear();
  generations.clear();
  failed.clear();
  changed();
}
export function cancelSessionCompression(sessionId: string, forgetRecall = true) {
  generations.set(sessionId, (generations.get(sessionId) ?? 0) + 1);
  active.get(sessionId)?.cancel();
  active.delete(sessionId);
  prepared.delete(sessionId);
  if (forgetRecall) recalled.delete(sessionId);
  failed.delete(sessionId);
  changed();
}

export async function requestCompression(
  sessionId: string,
  revision: number,
  tip: number,
  auto?: { messageId: string; configRevision?: number },
  model?: CompressionModel,
) {
  watch();
  const settings = compressionOptions();
  if (model?.followDefault && !settings.useConversation) {
    settings.route = 'default';
    settings.target = '';
    settings.effort = 'auto';
  }
  const busy = active.has(sessionId);
  if (
    auto &&
    (busy ||
      !sceneEnabled('chat') ||
      !settings.enabled ||
      compressionPaused(sessionId) ||
      Array.from(active.values()).filter((j) => j.automatic).length >= settings.concurrency)
  ) {
    return { ok: true, skipped: true, summary: '', throughId: '' };
  }
  if (busy) throw new Error('此会话正在压缩，请稍后再试。');
  if (!settings.route) requireScene('chat');
  const controller = new AbortController();
  const job = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
  const scope = key();
  const task = {
    automatic: !!auto,
    valid: compressionGuard(sessionId),
    cancel: () => {
      controller.abort();
      if (scope === key())
        void requestJson('/api/ai/compress/stop', {
          method: 'POST',
          keepalive: true,
          body: JSON.stringify({ job }),
        }).catch(() => {});
    },
  };
  active.set(sessionId, task);
  failed.delete(sessionId);
  changed();
  try {
    const result = await requestJson<{ ok: boolean; skipped?: boolean; throughId: string; summary: string }>(
      '/api/ai/compress',
      {
        method: 'POST',
        signal: controller.signal,
        body: JSON.stringify({
          sessionId,
          revision,
          tip,
          job,
          settings,
          providerId: model?.providerId,
          model: model?.model,
          configRevision: model?.configRevision,
          rebuild: !auto && model?.rebuild === true,
          automatic: !!auto,
          ...auto,
        }),
      },
    );
    if (controller.signal.aborted || !task.valid()) throw new Error('压缩已取消。');
    return result;
  } finally {
    if (active.get(sessionId) === task) {
      active.delete(sessionId);
      changed();
    }
  }
}

// Background work never writes the session or queues a stale transcript.
// A foreground turn may use an already completed checkpoint without waiting.
export function preparedSummary(session: AiSession | null | undefined, tip?: number) {
  if (!session) return;
  const entry = prepared.get(session.id);
  if (
    !entry ||
    !entry.valid() ||
    entry.scope !== key() ||
    !compressionOptions().enabled ||
    entry.revision !== session.revision ||
    entry.messageId !== session.messages[tip ?? session.messages.length - 1]?.id
  )
    return;
  return entry.checkpoint;
}

export function recalledTurns(sessionId: string, messages: AiChatMessage[]) {
  const match = recalled.get(sessionId);
  if (!match || match.scope !== key() || match.messageId !== messages.at(-1)?.id) return [];
  return match.ids.flatMap(([question, answer]) => {
    const i = messages.findIndex((m) => m.id === question && m.role === 'user');
    if (i < 0 || messages[i + 1]?.id !== answer || messages[i + 1].role !== 'assistant') return [];
    return [{ question: messages[i], answer: messages[i + 1] }];
  });
}

export function compressionTurn(sessionId: string, model: CompressionModel, questionCount?: number) {
  watch();
  // By this point the foreground question is already committed. Any
  // compressor for the previous revision can no longer produce useful work.
  if (active.has(sessionId)) cancelSessionCompression(sessionId);
  const scope = key(),
    valid = compressionGuard(sessionId),
    settings = compressionOptions();
  let handled = false;
  const recall = settings.recall ? { material: settings.material, release: settings.release } : undefined;
  return {
    recall,
    done: (answer: Record<string, unknown>) => {
      if (handled) return;
      handled = true;
      const { revision, messageId, configRevision } = answer;
      if (!valid() || typeof revision !== 'number' || typeof messageId !== 'string' || answer.interruption)
        return;
      if (recall && Array.isArray(answer.recalled)) {
        const ids = answer.recalled
          .filter(
            (pair): pair is string[] =>
              Array.isArray(pair) && pair.length === 2 && pair.every((s) => typeof s === 'string'),
          )
          .slice(0, 3);
        if (ids.length) recalled.set(sessionId, { scope, messageId, ids });
      }
      if (
        !settings.enabled ||
        (model.followDefault === false && !settings.useConversation) ||
        compressionPaused(sessionId) ||
        (questionCount != null && questionCount <= settings.recent) ||
        prepared.get(sessionId)?.revision === revision
      )
        return;
      void api
        .compressAiContext(
          sessionId,
          revision,
          -1,
          {
            messageId,
            configRevision: typeof configRevision === 'number' ? configRevision : undefined,
          },
          model,
        )
        .then((result) => {
          if (!result.skipped && result.throughId && result.summary?.trim() && valid()) {
            prepared.set(sessionId, {
              scope,
              valid,
              revision,
              messageId,
              checkpoint: { throughId: result.throughId, text: result.summary },
            });
            changed();
          }
        })
        .catch(() => {
          if (valid()) {
            failed.set(sessionId, { revision, messageId });
            changed();
          }
        });
    },
  };
}
