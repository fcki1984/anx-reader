import { useLayoutEffect, useMemo, useState, useSyncExternalStore } from 'react';
import { cloudState, stateChange } from './cloudState';
import { libraryStorageKey } from './client';
import type { UseQueryResult } from '@tanstack/react-query';
import type { AiSession, CloudServicesConfig } from './types';
import { modelTargets } from './optionalModels';
import { requireScene, sceneOff, useSceneEnabled } from './scenePermissions';

type Choice = { id: string; route?: string } | null;
type Selection = { after: string; model?: Choice; scope?: string };
const selectionKey = (id: string) => libraryStorageKey('chat-choice-v1.' + id);
const changed = 'anx:chat-choice';
function subscribe(notify: () => void) {
  window.addEventListener(stateChange, notify);
  window.addEventListener(changed, notify);
  return () => {
    window.removeEventListener(stateChange, notify);
    window.removeEventListener(changed, notify);
  };
}

// A pending choice survives a title, role or branch change. A newer
// answer or a changed model binding supersedes the pending selection.
function afterAnswer(session?: AiSession | null) {
  const messages = session?.messages ?? [];
  for (let i = messages.length - 1; i >= 0; --i) {
    if (messages[i].role === 'assistant' && !messages[i].internal) return messages[i].id;
  }
  return '';
}
function pending(raw: string | null, after: string): Selection {
  if (raw) {
    try {
      const value = JSON.parse(raw);
      if (value?.after === after) return value;
    } catch {
      // Never replace an unreadable explicit choice with the scene model.
      return { after, model: { id: '' } };
    }
  }
  return { after };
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
    scene: choices.find((c) => c.id === pair(scene?.id, scene?.model)),
    providers: ai?.providers,
  };
}

// 7018 stored the actual destination without saying whether it was chosen
// manually. Match native history loading once, when this conversation opens.
// Never infer a provider from a message's model alias or from a partial pair.
function restoredModel(session: AiSession | null | undefined, models: ReturnType<typeof catalog>): Choice {
  if (!session?.messages.length || session.modelSelection === 'scene') return null;
  if (!session.serviceId && !session.model && !session.modelSelection) return null;
  const id = pair(session.serviceId, session.model);
  if (session.modelEndpoint) {
    const provider = models.providers?.find((p) => p.id === session.serviceId);
    const protocol = provider?.modelProtocols?.[session.model ?? ''] ?? provider?.protocol;
    if (!provider?.endpointTag || session.modelEndpoint !== provider.endpointTag + ':' + protocol)
      return { id };
  }
  if (!session.modelSelection && id === models.scene?.id) return null;
  return { id, route: models.choices.find((model) => model.id === id)?.route };
}

export function useChatModel(
  session: AiSession | null | undefined,
  config: UseQueryResult<CloudServicesConfig>,
  onChange: () => void,
) {
  const models = useMemo(() => catalog(config.data), [config.data]);
  const latest = useMemo(() => afterAnswer(session), [session?.messages]);
  const after = JSON.stringify([
    latest,
    session?.serviceId,
    session?.model,
    session?.modelSelection,
    session?.modelEndpoint,
  ]);
  const key = JSON.stringify([session?.id, after]);
  const [history, setHistory] = useState<{ key: string; choice: Choice }>();
  const [override, setOverride] = useState<Choice>();
  const previous = history?.key === key ? history.choice : restoredModel(session, models);
  useLayoutEffect(() => {
    if (config.data && history?.key !== key) setHistory({ key, choice: previous });
  }, [key, config.data, history, previous]);
  const destination = session ? selectionKey(session.id) : '';
  const read = () => (destination ? cloudState.getItem(destination) : null);
  const raw = useSyncExternalStore(subscribe, read);
  // A new conversation is assigned its ID after the first question is saved.
  // Keep the initiating request bound to that ID until it actually dispatches.
  let dispatchKey = destination;
  let expected = raw;
  const stored = pending(raw, after);
  const change = (patch: Partial<Selection>, id = session?.id) => {
    if (!id) return;
    const dest = selectionKey(id);
    const current = pending(cloudState.getItem(dest), after);
    cloudState.setItem(dest, JSON.stringify({ ...current, ...patch }));
    window.dispatchEvent(new Event(changed));
  };
  const chosen = session ? stored.model : override;
  const choice = chosen === undefined ? previous : chosen;
  const actual = choice
    ? models.choices.find((c) => c.route === choice.route && c.id === choice.id)
    : models.scene;
  const [providerId, model] = actual ? (JSON.parse(actual.id) as string[]) : [];
  const enabled = useSceneEnabled('chat');
  const modelIssue = config.isError
    ? '无法核对对话模型，请重试'
    : !config.data
      ? '正在核对对话模型…'
      : !actual
        ? choice
          ? models.choices.some((model) => model.id === choice.id)
            ? '请重新选择对话模型（服务地址或协议已变化）'
            : '请重新选择对话模型（原模型不可用）'
          : '对话场景不可用，请重新选择对话模型或检查设置'
        : '';
  return {
    scene: models.scene,
    choices: models.choices,
    issue: enabled ? modelIssue : sceneOff('chat'),
    modelIssue,
    enabled,
    label: actual?.label,
    canRetry: enabled && (config.isError || (!!modelIssue && !!config.data && !models.choices.length)),
    model,
    value: choice ? (actual?.id ?? 'unavailable') : '',
    request: {
      ...(choice && actual ? { providerId, model } : {}),
      chatTarget: actual?.route,
    },
    choose(id: string) {
      const current = models.choices.find((c) => c.id === id);
      if (id && !current) return;
      const model = current ? { id, route: current.route } : null;
      if (session) change({ model });
      else setOverride(model);
      onChange();
    },
    current: () => !dispatchKey || cloudState.getItem(dispatchKey) === expected,
    scope: stored.scope,
    chooseScope: (scope: string) => change({ scope }),
    remember(id: string) {
      if (session) return;
      dispatchKey = selectionKey(id);
      if (cloudState.getItem(dispatchKey) !== null) return;
      if (override !== undefined) change({ model: override }, id);
      expected = cloudState.getItem(dispatchKey);
    },
    reset: () => setOverride(undefined),
    retry: () => void config.refetch(),
    // A provider can be removed or redirected in another tab before the
    // question is saved. The stream checks this same tuple again on arrival.
    async verify() {
      if (!enabled || modelIssue || !actual) return false;
      requireScene('chat');
      const latest = await config.refetch();
      requireScene('chat');
      if (!latest.isSuccess) return false;
      if (read() !== raw) throw new Error('对话模型或检索范围已变化，请核对后继续。');
      const updated = catalog(latest.data);
      const target = choice ? updated.choices.find((c) => c.id === choice.id) : updated.scene;
      if (target?.route !== actual.route) throw new Error('对话模型或地址已变化，请核对后继续。');
      return true;
    },
  };
}

export type ChatModel = ReturnType<typeof useChatModel>;
