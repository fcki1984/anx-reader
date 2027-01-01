import { cloudState, stateChange } from './cloudState';
import { api, authChangeKey, libraryChangeEvent, libraryStorageKey, requestJson } from './client';
import type { AiChatMessage, AiSession, RequestUsage } from './types';
import { requireScene, sceneEnabled } from './scenePermissions';
import { branchSummary, summaryBoundary, visibleMessages } from './context';

export const compressionDefaults = {
  enabled: false,
  route: '',
  target: '',
  useConversation: false,
  effort: 'auto',
  trigger: 90,
  release: 37.5,
  recent: 6,
  // An omitted value follows recent. Zero is an explicit opt-out.
  handoffTurns: undefined as number | undefined,
  toolRecent: 2,
  // Zero delegates each budget to the actual model window. Do not
  // replace a saved library's explicit limits with these defaults.
  output: 0,
  material: 0,
  batch: 0,
  retries: 2,
  timeout: 600,
  concurrency: 1,
  coldAfter: 30,
  coldTrigger: 45,
  recall: false,
  template: '',
};
export type CompressionOptions = typeof compressionDefaults;
export const compressionKey = () => libraryStorageKey('autoCompact-v1');
const key = compressionKey;
const resultKey = (id: string) => libraryStorageKey('autoCompact-result-v1.' + id);
const token = () => Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
function policyStamp() {
  try {
    return JSON.parse(cloudState.getItem(key()) ?? '{}').stamp ?? '';
  } catch {
    return '';
  }
}

export function compressionOptions(): CompressionOptions {
  try {
    const { stamp: _stamp, ...data } = JSON.parse(cloudState.getItem(key()) ?? '{}');
    return {
      ...compressionDefaults,
      ...data,
      enabled: data?.enabled === true,
      recall: data?.recall === true,
      useConversation: data?.useConversation === true,
      handoffTurns: data?.handoffTurns ?? undefined,
    };
  } catch {
    return { ...compressionDefaults };
  }
}
export function saveCompression(options: CompressionOptions) {
  cloudState.setItem(key(), JSON.stringify({ ...options, stamp: token() }));
  cancelCompression();
}

export type CompressionModel = {
  // Missing keeps older libraries' explicit settings. False marks a
  // stopped or unavailable shared model and must never fall back to chat.
  followDefault?: boolean;
  providerId?: string;
  model?: string;
  configRevision?: number;
  rebuild?: boolean;
};
type Checkpoint = NonNullable<AiSession['contextSummary']>;
// A saved checkpoint belongs to a single, already committed answer. No
// transcript or in-progress network job is copied to another browser.
export type CompressionUsage = RequestUsage & {
  requestCount?: number;
  requests?: (RequestUsage & { request: number })[];
};
export type CompressionDecision = {
  stage: 'before' | 'after' | 'manual';
  action: 'prepared' | 'applied' | 'deferred' | 'skipped' | 'failed';
  reason:
    | 'idle'
    | 'trigger'
    | 'window'
    | 'below'
    | 'warm'
    | 'no_history'
    | 'busy'
    | 'unavailable'
    | 'unchanged'
    | 'manual'
    | 'failed'
    | 'model_length'
    | 'partial';
  beforeTokens?: number;
  afterTokens?: number;
  windowTokens?: number;
  triggerTokens?: number;
  targetTokens?: number;
  reservedTokens?: number;
  cacheReadTokens?: number;
  inputTokens?: number;
  idleMinutes?: number;
  throughId?: string;
  requests?: number;
  usage?: CompressionUsage;
};
export type CompressionReceipt = {
  decisions?: CompressionDecision[];
  handoff?: { throughId: string; used: boolean; remaining: number; partial?: boolean };
  toolCompaction?: {
    covered: number;
    retained: number;
    summarized?: number;
    notShorter?: number;
    requests?: number;
    failed?: boolean;
    prefixRequests?: number;
    evidenceOutsideWindow?: boolean;
    usage?: CompressionUsage;
  };
};
type Result = CompressionReceipt & {
  revision: number;
  messageId: string;
  sessionStamp: string;
  policyStamp: string;
  checkpoint?: Checkpoint;
  recalled?: string[][];
  failed?: boolean;
  managed?: boolean;
  reason?: 'cold' | 'before' | 'after';
  applied?: 'cold' | 'before';
  partial?: boolean;
};
function resultFor(id: string): Result | undefined {
  try {
    const saved: Result | null = JSON.parse(cloudState.getItem(resultKey(id)) ?? 'null');
    if (saved && saved.policyStamp === policyStamp() && saved.sessionStamp === sessionStamp(id)) return saved;
  } catch {}
}
function putResult(id: string, value: Result) {
  const prior = resultFor(id);
  if (prior && prior.revision > value.revision) return;
  cloudState.setItem(resultKey(id), JSON.stringify(value));
  changed();
}
const active = new Map<string, { cancel: () => void; automatic: boolean; valid: () => boolean }>();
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
    return cloudState.getItem(sessionKey(id)) ?? '';
  } catch {
    return '';
  }
}
export function compressionPaused(id: string) {
  return sessionStamp(id).startsWith('paused.');
}
function turnResult(session: AiSession, tip?: number) {
  const result = resultFor(session.id);
  const activeTip = tip ?? session.activeTip ?? session.messages.length - 1;
  if (!result || result.revision !== session.revision || result.messageId !== session.messages[activeTip]?.id)
    return;
  if (result.checkpoint) {
    const path = visibleMessages(session.messages, activeTip);
    const candidate = summaryBoundary(path, result.checkpoint);
    // The hub only adopts checkpoints that advance this branch. A stale
    // result must never replace a newer summary in the next question.
    if (candidate < 0 || candidate <= summaryBoundary(path, branchSummary(session, path))) return;
  }
  return result;
}
export function compressionStatus(session: AiSession, tip?: number) {
  const report = turnResult(session, tip);
  const task = active.get(session.id);
  return {
    automatic: task?.automatic === true,
    manual: task?.automatic === false,
    failed: !!report?.failed,
    report,
  };
}
// Recheck stamps at use time, even before an external change event arrives.
export function compressionGuard(id: string) {
  const scope = key(),
    start = epoch,
    generation = generations.get(id),
    stamp = sessionStamp(id),
    settings = policyStamp();
  return () =>
    scope === key() &&
    start === epoch &&
    generations.get(id) === generation &&
    stamp === sessionStamp(id) &&
    settings === policyStamp();
}
export function resetSessionCompression(id: string, paused?: boolean) {
  const previous = resultFor(id);
  const state = (paused ?? compressionPaused(id)) ? 'paused.' : 'active.';
  cloudState.setItem(sessionKey(id), state + (paused == null ? 'clear.' : 'toggle.') + token());
  if (paused != null && previous?.recalled?.length) {
    putResult(id, { ...previous, sessionStamp: sessionStamp(id), checkpoint: undefined, failed: undefined });
  } else cloudState.removeItem(resultKey(id));
  cancelSessionCompression(id);
}
let epoch = 0;
let watching = false;
function watch() {
  if (watching) return;
  watching = true;
  window.addEventListener(libraryChangeEvent, cancelCompression);
  window.addEventListener('pagehide', cancelCompression);
  window.addEventListener('anx:cloud-paused', cancelCompression);
  window.addEventListener('storage', (event) => {
    if (!event.key || event.key === authChangeKey) cancelCompression();
  });
  window.addEventListener(stateChange, (event) => {
    const updates = (event as CustomEvent<string[]>).detail;
    if (updates.includes(key())) return cancelCompression();
    for (const [id, task] of active) {
      if (updates.includes(sessionKey(id)) && !task.valid()) {
        task.cancel();
        active.delete(id);
      }
    }
    if (updates.some((name) => name.startsWith('["autoCompact-'))) changed();
  });
}

export function cancelCompression() {
  epoch++;
  for (const job of active.values()) job.cancel();
  active.clear();
  generations.clear();
  changed();
}
export function cancelSessionCompression(sessionId: string) {
  generations.set(sessionId, (generations.get(sessionId) ?? 0) + 1);
  active.get(sessionId)?.cancel();
  active.delete(sessionId);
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
      controller.abort(new DOMException('压缩已取消。', 'AbortError'));
      if (scope === key())
        void requestJson('/api/ai/compress/stop', {
          method: 'POST',
          keepalive: true,
          body: JSON.stringify({ job }),
        }).catch(() => {});
    },
  };
  active.set(sessionId, task);
  changed();
  try {
    const result = await requestJson<{
      ok: boolean;
      skipped?: boolean;
      throughId: string;
      summary: string;
      decision?: CompressionDecision;
    }>('/api/ai/compress', {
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
    });
    if (controller.signal.aborted || !task.valid()) throw new Error('压缩已取消。');
    return result;
  } finally {
    if (active.get(sessionId) === task) {
      active.delete(sessionId);
      changed();
    }
  }
}

// The active branch can pick up an already completed cloud checkpoint
// without waiting. The next question commits it to the conversation.
export function preparedSummary(session: AiSession | null | undefined, tip?: number) {
  if (!session) return;
  const entry = turnResult(session, tip);
  if (entry?.checkpoint?.throughId && !compressionPaused(session.id) && compressionOptions().enabled)
    return entry.checkpoint;
}

// Only remove legacy browser-produced checkpoints. The server owns its
// report and may already have updated it while the next turn was starting.
export function consumePreparedSummary(id: string, revision?: number) {
  const prior = resultFor(id);
  if (prior?.managed === true || !prior?.checkpoint || prior.revision !== revision) return;
  cloudState.removeItem(resultKey(id));
  changed();
}

export function recalledTurns(sessionId: string, messages: AiChatMessage[]) {
  const match = resultFor(sessionId);
  if (!Array.isArray(match?.recalled) || match.messageId !== messages.at(-1)?.id) return [];
  const positions = new Map(messages.map((m, i) => [m.id, i]));
  const seen = new Set<string>();
  return match.recalled.flatMap((pair) => {
    if (!Array.isArray(pair) || pair.length !== 2) return [];
    const [question, answer] = pair;
    const i = positions.get(question);
    if (
      i == null ||
      seen.has(question) ||
      messages[i].internal ||
      messages[i].role !== 'user' ||
      messages[i + 1]?.id !== answer ||
      messages[i + 1].role !== 'assistant' ||
      messages[i + 1].internal ||
      messages[i + 1].interruption
    )
      return [];
    seen.add(question);
    return [{ question: messages[i], answer: messages[i + 1] }];
  });
}

export function compressionTurn(sessionId: string, model: CompressionModel, questionCount?: number) {
  watch();
  // By this point the foreground question is already committed. Any
  // compressor for the previous revision can no longer produce useful work.
  if (active.has(sessionId)) cancelSessionCompression(sessionId);
  const valid = compressionGuard(sessionId),
    settings = compressionOptions();
  let handled = false;
  const recall = settings.recall ? { material: settings.material, release: settings.release } : undefined;
  return {
    recall,
    done: (answer: Record<string, unknown>) => {
      if (handled) return;
      handled = true;
      if (answer.managedCompression === true) return;
      const { revision, messageId, configRevision } = answer;
      if (!valid() || typeof revision !== 'number' || typeof messageId !== 'string' || answer.interruption)
        return;
      const previous = resultFor(sessionId);
      if (
        previous &&
        (previous.revision > revision || (previous.revision === revision && previous.checkpoint))
      )
        return;
      const snapshot: Result = {
        revision,
        messageId,
        policyStamp: policyStamp(),
        sessionStamp: sessionStamp(sessionId),
      };
      if (recall && Array.isArray(answer.recalled)) {
        const ids = answer.recalled.filter(
          (pair): pair is string[] =>
            Array.isArray(pair) && pair.length === 2 && pair.every((s) => typeof s === 'string'),
        );
        if (ids.length) snapshot.recalled = ids;
      }
      if (snapshot.recalled) putResult(sessionId, snapshot);
      else if (previous) cloudState.removeItem(resultKey(sessionId));
      if (
        !settings.enabled ||
        (model.followDefault === false && !settings.useConversation) ||
        compressionPaused(sessionId) ||
        (questionCount != null && questionCount <= settings.recent)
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
            putResult(sessionId, {
              ...snapshot,
              checkpoint: { throughId: result.throughId, text: result.summary },
            });
          }
        })
        .catch(() => {
          if (valid()) {
            putResult(sessionId, { ...snapshot, failed: true });
          }
        });
    },
  };
}
