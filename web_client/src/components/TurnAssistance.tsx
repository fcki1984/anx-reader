import { cloudState } from '../api/cloudState';
import { useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import { sceneEnabled } from '../api/scenePermissions';
import type { AiChatMessage, CloudServicesConfig } from '../api/types';
import { hasTaskDefault, taskDefault } from '../api/optionalModels';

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

type Result = { revision: number; suggestions?: string[]; unavailable?: string[] };
type Answer = { messageId?: string; revision?: number; interruption?: string; suggestions?: string[] };
// Request suggestions only for a just-completed send. React renders, history
// reloads, remounts and branch changes must not incur additional model calls.
export function useTurnAssistance() {
  const [response, set] = useState<{ sessionId: string; messageId: string; result: Result }>();
  const request = useRef(0);
  const client = useQueryClient();
  const options = () => {
    const current = assistanceOptions();
    const config = client.getQueryData<CloudServicesConfig>(['servicesConfig']);
    const followUpDefault =
      !!current.followUp &&
      current.followUp !== 'inline' &&
      (current.followUp === 'default' || hasTaskDefault(config, 'followUp'));
    if (followUpDefault) {
      const model = taskDefault(config, 'followUp');
      current.followUp = model?.id ?? '';
      current.followUpTarget = model?.target ?? '';
      current.followUpEffort = model?.effort ?? 'auto';
    }
    return { ...current, followUpDefault };
  };
  const turn = useRef<ReturnType<typeof options> | null>(null);
  const startTurn = () => {
    turn.current = options();
    if (!sceneEnabled('title')) turn.current.title = '';
    return { sameTurnSuggestions: turn.current.followUp === 'inline' };
  };
  const reset = () => {
    request.current++;
    turn.current = null;
    set(undefined);
  };
  const run = async (
    sessionId: string,
    answer: Answer,
    first: boolean,
    refresh?: (before: number, after: number) => void,
  ) => {
    const { messageId, revision } = answer;
    const settings = turn.current;
    turn.current = null;
    if (!settings || !messageId || !revision || answer.interruption || !sceneEnabled('chat')) return;
    const latest = options();
    const title =
      first &&
      sceneEnabled('title') &&
      !!settings.title &&
      latest.title === settings.title &&
      latest.titleTarget === settings.titleTarget;
    const followUp =
      latest.followUp === settings.followUp &&
      latest.followUpTarget === settings.followUpTarget &&
      latest.followUpDefault === settings.followUpDefault &&
      latest.followUpEffort === settings.followUpEffort
        ? settings.followUp
        : '';
    const inline = followUp === 'inline';
    const separate = inline ? '' : followUp;
    if (!title && !followUp) return;
    const key = libraryStorageKey('turn-assistance-v1');
    const sequence = ++request.current;
    let result: Result = { revision };
    if (title || separate)
      try {
        result = await requestJson<Result>('/api/ai/turn-assistance', {
          method: 'POST',
          body: JSON.stringify({
            sessionId,
            messageId,
            revision,
            title,
            expectedTitleModel: title ? settings.title : undefined,
            titleTarget: title ? settings.titleTarget : undefined,
            followUpTarget: separate ? settings.followUpTarget : undefined,
            followUp: separate || undefined,
            followUpDefault: (separate && settings.followUpDefault) || undefined,
            followUpEffort: separate ? settings.followUpEffort : undefined,
          }),
        });
      } catch {
        result = { revision, unavailable: ['response'] };
      }
    if (key !== libraryStorageKey('turn-assistance-v1')) return;
    if (result.revision !== revision) void client.invalidateQueries({ queryKey: ['aiSessions'] });
    if (sequence !== request.current) return;
    if (inline) {
      result.suggestions = answer.suggestions;
      if (!answer.suggestions?.length) result.unavailable = [...(result.unavailable ?? []), 'followUp'];
    }
    if (result.revision !== revision) refresh?.(revision, result.revision);
    set({ sessionId, messageId, result });
  };
  const render = (sessionId: string, last: AiChatMessage | undefined, append: (text: string) => void) => {
    if (!response || sessionId !== response.sessionId || last?.id !== response.messageId) return null;
    const { suggestions, unavailable } = response.result;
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
  return { run, reset, render, startTurn };
}
