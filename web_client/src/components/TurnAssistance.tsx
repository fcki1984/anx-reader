import { useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import { sceneEnabled } from '../api/scenePermissions';
import type { AiChatMessage } from '../api/types';

export function assistanceOptions() {
  let value;
  try {
    value = JSON.parse(localStorage.getItem(libraryStorageKey('turn-assistance-v1')) ?? '{}');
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
  const turn = useRef<ReturnType<typeof assistanceOptions> | null>(null);
  const startTurn = () => {
    turn.current = assistanceOptions();
    if (!sceneEnabled('title')) turn.current.title = '';
    return { sameTurnSuggestions: turn.current.followUp === 'inline' };
  };
  const client = useQueryClient();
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
    const latest = assistanceOptions();
    const title =
      first &&
      sceneEnabled('title') &&
      !!settings.title &&
      latest.title === settings.title &&
      latest.titleTarget === settings.titleTarget;
    const followUp =
      latest.followUp === settings.followUp && latest.followUpTarget === settings.followUpTarget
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
      <div className="my-2 flex flex-wrap gap-2 text-sm" aria-label="本轮追问">
        {suggestions?.map((q) => (
          <button
            type="button"
            key={q}
            className="max-w-full break-words rounded-2xl border px-3 py-2 text-left"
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
