import { RefreshCw } from 'lucide-react';
import type { ChatModel } from '../api/chatModel';

// Keep the destination visible above the fold, including in the reader's
// half-height panel where the permission controls scroll independently.
export function ChatModelPicker({
  model,
  disabled,
  book = false,
}: {
  model: ChatModel;
  disabled: boolean;
  book?: boolean;
}) {
  return (
    <div className={'flex min-w-0 items-center gap-1 ' + (book ? 'flex-1' : 'max-w-[min(100%,16rem)]')}>
      <select
        aria-label="本次对话模型"
        title={model.issue || model.label}
        data-testid="chat-model-select"
        className="h-8 min-w-0 flex-1 truncate rounded-xl border px-2 text-xs"
        style={{ backgroundColor: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
        value={model.issue ? 'unavailable' : model.value}
        disabled={disabled || !model.enabled || !model.choices.length}
        onChange={(event) => model.choose(event.target.value)}
      >
        {model.issue && (
          <option value="unavailable" disabled>
            {model.issue}
          </option>
        )}
        <option value="" disabled={!model.scene}>
          {model.scene ? `${model.scene.label}（跟随场景）` : '对话场景不可用'}
        </option>
        {model.choices.map((choice) => (
          <option key={choice.id} value={choice.id}>
            {choice.label}
          </option>
        ))}
      </select>
      {model.canRetry && (
        <button type="button" className="shrink-0 p-1" aria-label="重新读取模型" onClick={model.retry}>
          <RefreshCw size={15} />
        </button>
      )}
    </div>
  );
}
