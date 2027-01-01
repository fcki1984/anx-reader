import { cloudState } from '../api/cloudState';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey } from '../api/client';
import { sceneEnabled } from '../api/scenePermissions';
import type { AiChatMessage, AiTurn, CloudServicesConfig, TurnAssistanceRequest } from '../api/types';
import { hasTaskDefault, modelList, modelTargets, taskDefault } from '../api/optionalModels';

export function assistanceOptions() {
  let value;
  try {
    value = JSON.parse(cloudState.getItem(libraryStorageKey('turn-assistance-v1')) ?? '{}');
  } catch {}
  return {
    followUpEffort: ['low', 'medium', 'high'].includes(value?.followUpEffort)
      ? String(value.followUpEffort)
      : 'auto',
    titleTarget: typeof value?.titleTarget === 'string' ? value.titleTarget : '',
    followUpTarget: typeof value?.followUpTarget === 'string' ? value.followUpTarget : '',
    title: typeof value?.title === 'string' ? value.title : '',
    followUp: typeof value?.followUp === 'string' ? value.followUp : '',
  };
}

// A provider can be reorganized while its exact configured title model,
// URL and effective protocol stay the same. Never infer a different model,
// choose among accounts sharing an endpoint or rewrite a stored preference.
export function titleSelection(
  options: Pick<ReturnType<typeof assistanceOptions>, 'title' | 'titleTarget'>,
  config?: CloudServicesConfig,
) {
  const scene = config?.ai.scenes?.title;
  const providers = config?.ai.providers ?? [];
  const model = scene && modelTargets(providers).find(
    choice => choice.providerId === scene.id && choice.model === scene.model,
  );
  if (!model || !scene || !options.title || options.titleTarget !== model.target)
    return { model, enabled: false };
  if (options.title === model.id) return { model, enabled: true };
  try {
    const prior = JSON.parse(options.title);
    if (!Array.isArray(prior) || prior.length !== 2 || typeof prior[0] !== 'string' ||
      !prior[0].trim() || prior[0] === scene.id || prior[1] !== scene.model)
      return { model, enabled: false };
    // Include disabled duplicates. Turning off one of two accounts does not
    // authorize switching the user's earlier choice to the other account.
    const matches = providers.filter(p =>
      modelList(p).includes(scene.model) &&
      JSON.stringify([p.baseUrl, p.modelProtocols?.[scene.model] ?? p.protocol]) === options.titleTarget
    );
    return { model, enabled: matches.length === 1 && matches[0].id === scene.id };
  } catch {
    return { model, enabled: false };
  }
}

// Bind paid work to the original submission. Reopening a chat, recovering a
// background reply or switching branches can only read the saved receipt.
export function useTurnAssistance() {
  const client = useQueryClient();
  const startTurn = () => {
    const current = assistanceOptions();
    const config = client.getQueryData<CloudServicesConfig>(['servicesConfig']);
    const enabled = sceneEnabled('chat');
    const selection = titleSelection(current, config);
    const title = enabled && sceneEnabled('title') && selection.enabled && selection.model?.id;
    const inline = enabled && current.followUp === 'inline';
    const separate = enabled && !inline && current.followUp;
    const followDefault = !!separate && (separate === 'default' || hasTaskDefault(config, 'followUp'));
    const model = followDefault ? taskDefault(config, 'followUp') : undefined;
    const followUp = followDefault ? model?.id : separate;
    const turnAssistance: TurnAssistanceRequest = {
      ...(title && {
        expectedTitleModel: title,
        titleTarget: current.titleTarget,
        ...(title !== current.title && { originalTitleModel: current.title }),
      }),
      ...(followUp && {
        followUp,
        followUpDefault: followDefault,
        followUpTarget: model?.target ?? current.followUpTarget,
        followUpEffort: model?.effort ?? current.followUpEffort,
      }),
    };
    return { sameTurnSuggestions: inline, turnAssistance };
  };
  const render = (
    sessionId: string,
    last: AiChatMessage | undefined,
    turns: AiTurn[],
    append: (text: string) => void,
  ) => {
    if (!sessionId || !last?.id || last.role !== 'assistant' || last.interruption) return null;
    const result = turns.find((t) =>
      t.sessionId === sessionId && t.messageId === last.id && t.status === 'done'
    )?.assistance;
    if (!result?.suggestions?.length && !result?.unavailable?.length) return null;
    const { suggestions, unavailable } = result;
    return (
      <div className="my-2 grid justify-items-start gap-1" aria-label="本轮追问"
        style={{ fontSize: 'max(13px, calc(var(--anx-chat-size-px, 16px) * 0.85))' }}>
        {suggestions?.map((q) => (
          <button
            type="button"
            key={q}
            className="min-w-0 max-w-full rounded-xl border px-3 py-2 text-left [overflow-wrap:anywhere]"
            style={{ borderColor: 'var(--anx-outline-variant)', color: 'var(--anx-primary)' }}
            onClick={() => append(q)}
          >
            {q}
          </button>
        ))}
        {!!unavailable?.length && (
          <p role="status" style={{ color: 'var(--anx-on-surface-variant)' }}>
            {unavailable
              .map((v) => (v === 'title' ? '标题' : v === 'followUp' ? '追问' : '对话辅助'))
              .join('、')}
            生成未完成，回答已保存。
          </p>
        )}
      </div>
    );
  };
  return { render, startTurn };
}
