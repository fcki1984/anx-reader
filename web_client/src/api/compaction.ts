import { api, authChangeKey, libraryChangeEvent, libraryStorageKey, requestJson } from './client';
import type { AiChatMessage, AiSession } from './types';

export const compressionDefaults = {
  enabled: false,
  route: '',
  target: '',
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
    };
  } catch {
    return { ...compressionDefaults };
  }
}
export function saveCompression(options: CompressionOptions) {
  localStorage.setItem(key(), JSON.stringify(options));
  cancelCompression();
}

type Model = { providerId?: string; model?: string };
type Checkpoint = NonNullable<AiSession['contextSummary']>;
type Completed = {
  revision: number;
  messageId: string;
  scope: string;
  checkpoint: Checkpoint;
};
const prepared = new Map<string, Completed>();
const recalled = new Map<string, { scope: string; messageId: string; ids: string[][] }>();
const active = new Map<string, { cancel: () => void; automatic: boolean }>();
let epoch = 0;
let watching = false;
function watch() {
  if (watching) return;
  watching = true;
  window.addEventListener(libraryChangeEvent, cancelCompression);
  window.addEventListener('pagehide', cancelCompression);
  window.addEventListener('storage', (event) => {
    if (!event.key || event.key === key() || event.key === authChangeKey) cancelCompression();
  });
}

export function cancelCompression() {
  epoch++;
  for (const job of active.values()) job.cancel();
  active.clear();
  prepared.clear();
  recalled.clear();
}
export function cancelSessionCompression(sessionId: string) {
  active.get(sessionId)?.cancel();
  active.delete(sessionId);
  prepared.delete(sessionId);
  recalled.delete(sessionId);
}

export async function requestCompression(
  sessionId: string,
  revision: number,
  tip: number,
  auto?: { messageId: string; configRevision?: number },
  model?: Model,
) {
  watch();
  const settings = compressionOptions();
  const busy = active.has(sessionId);
  if (
    auto &&
    (busy ||
      !settings.enabled ||
      Array.from(active.values()).filter((j) => j.automatic).length >= settings.concurrency)
  ) {
    return { ok: true, skipped: true, summary: '', throughId: '' };
  }
  if (busy) throw new Error('此会话正在压缩，请稍后再试。');
  const controller = new AbortController();
  const job = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
  const scope = key();
  const task = {
    automatic: !!auto,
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
          automatic: !!auto,
          ...auto,
        }),
      },
    );
    if (controller.signal.aborted || scope !== key()) throw new Error('压缩已取消。');
    return result;
  } finally {
    if (active.get(sessionId) === task) active.delete(sessionId);
  }
}

// Background work never writes the session or queues a stale transcript.
// A foreground turn may use an already completed checkpoint without waiting.
export function preparedSummary(session: AiSession | null | undefined, tip?: number) {
  if (!session) return;
  const entry = prepared.get(session.id);
  if (
    !entry ||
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

export function compressionTurn(sessionId: string, model: Model, questionCount?: number) {
  watch();
  // By this point the foreground question is already committed. Any
  // compressor for the previous revision can no longer produce useful work.
  if (active.has(sessionId)) cancelSessionCompression(sessionId);
  const scope = key(),
    start = epoch,
    settings = compressionOptions();
  let handled = false;
  const recall = settings.recall ? { material: settings.material, release: settings.release } : undefined;
  return {
    recall,
    done: (answer: Record<string, unknown>) => {
      if (handled) return;
      handled = true;
      const { revision, messageId, configRevision } = answer;
      if (
        epoch !== start ||
        scope !== key() ||
        typeof revision !== 'number' ||
        typeof messageId !== 'string' ||
        answer.interruption
      )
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
          if (
            !result.skipped &&
            result.throughId &&
            result.summary?.trim() &&
            epoch === start &&
            scope === key()
          ) {
            prepared.set(sessionId, {
              scope,
              revision,
              messageId,
              checkpoint: { throughId: result.throughId, text: result.summary },
            });
          }
        })
        .catch(() => {
          /* Keep the last checkpoint and original conversation. Retry after a later reply. */
        });
    },
  };
}
