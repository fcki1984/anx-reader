import { useLayoutEffect, useMemo, useRef, useSyncExternalStore } from 'react';
import { cloudState, stateChange } from './cloudState';
import { libraryStorageKey } from './client';
import type { UseQueryResult } from '@tanstack/react-query';
import type { AiSession, CloudServicesConfig } from './types';
import { modelTargets } from './optionalModels';
import { outputWarnings } from './modelParameters';
import { hasNewChatDraft } from './useChatDraft';
import { requireScene, sceneOff, useSceneEnabled } from './scenePermissions';

type Choice = { id: string; route?: string; endpoint?: string };
type Selection = { after: string; model?: Choice; pinned?: boolean; scope?: string };
const selectionKey = (id: string) => libraryStorageKey('chat-choice-v1.' + id);
const draftKey = (book: string) => libraryStorageKey('chat-draft-model-v1.' + JSON.stringify(book));
const changed = 'anx:chat-choice';
function subscribe(notify: () => void) {
  window.addEventListener(stateChange, notify);
  window.addEventListener(changed, notify);
  return () => {
    window.removeEventListener(stateChange, notify);
    window.removeEventListener(changed, notify);
  };
}

// 2.1.8 tied the temporary model and scope to the most recent answer.
// A saved model now applies across turns. The scope keeps its old lifetime.
function afterAnswer(session?: AiSession | null) {
  const messages = session?.messages ?? [];
  for (let i = messages.length - 1; i >= 0; --i) {
    if (messages[i].role === 'assistant' && !messages[i].internal) return messages[i];
  }
}

function pending(raw: string | null, after: string): Selection {
  if (raw) {
    try {
      const value = JSON.parse(raw);
      const same = value.after === after;
      const model = value.pinned || same ? value.model : undefined;
      return {
        after,
        ...(same && { scope: value.scope }),
        ...(model != null && {
          model: typeof model.id === 'string' ? model : { id: '' },
          pinned: value.pinned === true,
        }),
      };
    } catch {
      return { after, model: { id: '' } };
    }
  }
  return { after };
}

function save(key: string, value: Selection) {
  cloudState.setItem(key, JSON.stringify(value));
  window.dispatchEvent(new Event(changed));
}

const pair = (provider?: string, model?: string) => JSON.stringify([provider, model]);

function catalog(config?: CloudServicesConfig) {
  const ai = config?.ai;
  const choices = modelTargets(ai?.providers ?? []);
  const scene = ai?.scenes
    ? ai.scenes.chat
    : ai?.providers.find((provider) => provider.id === ai.activeProviderId);
  return {
    choices,
    warnings: outputWarnings(ai?.providers ?? [], choices),
    scene: choices.find((c) => c.id === pair(scene?.id, scene?.model)),
    providers: ai?.providers,
  };
}

// A legacy "scene" receipt still identifies the actual provider and model.
// Never guess a provider from a model alias or replace a missing destination.
function restoredModel(
  session: AiSession | null | undefined,
  models: ReturnType<typeof catalog>,
): Choice | undefined {
  if (!session) return models.scene;
  const answer = afterAnswer(session);
  if (!session.serviceId && !session.model && !session.modelSelection && !answer?.model) {
    // A pre-catalogue transcript with no destination is unambiguous only
    // when the cloud library offers exactly one usable target.
    return models.choices.length === 1 ? models.choices[0] : { id: '' };
  }
  if (!session.serviceId || !session.model) return { id: '' };
  const id = pair(session.serviceId, session.model);
  const provider = models.providers?.find((p) => p.id === session.serviceId);
  const endpoint = session.modelEndpoint ?? provider?.legacyEndpoints?.[session.model];
  if (endpoint) return { id, endpoint };
  return models.choices.find((model) => model.id === id) ?? { id };
}

function unavailable(choice: Choice | undefined, models: ReturnType<typeof catalog>) {
  if (!choice) return '对话场景不可用，请重新选择对话模型或检查设置';
  const provider = models.providers?.find((p) =>
    [p.model, ...(p.models ?? [])].some((model) => pair(p.id, model) === choice.id),
  );
  const reason = !choice.id
    ? '无法确认原供应商和模型'
    : provider?.enabled === false
      ? '原供应商已停用'
      : models.choices.some((model) => model.id === choice.id)
        ? '服务地址或协议已变化'
        : '原模型不可用';
  return '请重新选择对话模型（' + reason + '）';
}

export function useChatModel(
  session: AiSession | null | undefined,
  config: UseQueryResult<CloudServicesConfig>,
  onChange: () => void,
  draftBook: string | null = '',
) {
  const models = useMemo(() => catalog(config.data), [config.data]);
  const after = JSON.stringify([
    afterAnswer(session)?.id ?? '',
    session?.serviceId,
    session?.model,
    session?.modelSelection,
    session?.modelEndpoint,
  ]);
  // Do not open or initialize a draft while reading an existing session.
  const destination = session ? selectionKey(session.id) : draftBook === null ? '' : draftKey(draftBook);
  const read = () => (destination ? cloudState.getItem(destination) : null);
  const raw = useSyncExternalStore(subscribe, read);
  const stored = pending(raw, after);
  const choice = stored.model ?? restoredModel(session, models);
  const actual = models.choices.find(
    (c) =>
      c.id === choice?.id && (choice.endpoint ? c.endpoint === choice.endpoint : c.route === choice.route),
  );
  const enabled = useSceneEnabled('chat');
  const modelIssue = config.isError
    ? '无法核对对话模型，请重试'
    : !config.data
      ? '正在核对对话模型…'
      : !actual
        ? unavailable(choice, models)
        : '';
  const pin = (key: string, selected: Choice, current: Selection) =>
    save(key, {
      ...current,
      pinned: true,
      model: selected.endpoint
        ? { id: selected.id, endpoint: selected.endpoint }
        : { id: selected.id, route: selected.route }, // Legacy catalogs without endpoint tags.
    });
  const consumed = useRef('');
  // Persist the first resolved destination even if no message has been sent.
  // Never recalculate it because a default, the transcript or a prefix changed.
  useLayoutEffect(() => {
    if (destination !== consumed.current) consumed.current = '';
    if (destination && !consumed.current && !modelIssue && actual && !stored.pinned && read() === raw)
      pin(destination, actual, stored);
  }, [destination, actual, modelIssue, stored.pinned, raw]);
  let dispatchKey = destination;
  let expected = raw;
  return {
    choices: models.choices,
    warnings: models.warnings,
    issue: enabled ? modelIssue : sceneOff('chat'),
    modelIssue,
    enabled,
    label: actual?.label,
    canRetry: enabled && (config.isError || (!!modelIssue && !!config.data && !models.choices.length)),
    model: actual?.model,
    value: actual?.id ?? 'unavailable',
    request: {
      providerId: actual?.providerId,
      model: actual?.model,
      chatTarget: actual?.route,
    },
    choose(id: string) {
      const current = models.choices.find((c) => c.id === id);
      if (!current || !destination) return;
      pin(destination, current, pending(read(), after));
      onChange();
    },
    current: () => !dispatchKey || cloudState.getItem(dispatchKey) === expected,
    scope: stored.scope,
    chooseScope(scope: string) {
      if (session) save(destination, { ...pending(read(), after), scope });
    },
    remember(id: string) {
      if (session || !actual || !destination || draftBook === null || draftKey(draftBook) !== destination)
        return;
      dispatchKey = selectionKey(id);
      if (cloudState.getItem(dispatchKey) !== null) return;
      if (read() === raw && !hasNewChatDraft(draftBook)) {
        consumed.current = destination;
        cloudState.removeItem(destination);
      }
      pin(dispatchKey, actual, { after });
      expected = cloudState.getItem(dispatchKey);
    },
    startNew(book: string) {
      // Both chat surfaces reopen the same unsent text or attachment.
      // Only a genuinely empty composer can take today's default.
      if (hasNewChatDraft(book)) return;
      const key = draftKey(book);
      if (models.scene) pin(key, models.scene, { after: '' });
      else {
        cloudState.removeItem(key);
        window.dispatchEvent(new Event(changed));
      }
    },
    retry: () => void config.refetch(),
    async verify() {
      if (!enabled || modelIssue || !actual) return false;
      requireScene('chat');
      await cloudState.flush();
      const latest = await config.refetch();
      requireScene('chat');
      if (!latest.isSuccess) return false;
      if (read() !== raw) throw new Error('对话模型或检索范围已变化，请核对后继续。');
      const target = catalog(latest.data).choices.find((c) => c.id === actual.id);
      if (target?.route !== actual.route) throw new Error('对话模型或地址已变化，请核对后继续。');
      return true;
    },
  };
}

export type ChatModel = ReturnType<typeof useChatModel>;
