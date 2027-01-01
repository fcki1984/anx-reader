import { ModelOptions } from './ModelOptions';
import { ResolvedSelect } from './ResolvedSelect';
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
  const warning = !model.issue && model.warnings.get(model.value);
  return (
    <>
      <div
        className={
          'anx-model-picker flex min-w-0 items-center gap-1 ' + (book ? 'flex-1' : 'max-w-[min(100%,16rem)]')
        }
      >
        <ResolvedSelect
          display={model.issue || model.label || '未配置'}
          aria-label="本次对话模型"
          title={model.issue || model.label}
          data-testid="chat-model-select"
          className="h-9 flex-1 text-xs"
          value={model.issue ? 'unavailable' : model.value}
          disabled={disabled || !model.enabled || !model.choices.length}
          onChange={(event) => model.choose(event.target.value)}
        >
          {model.issue && (
            <option value="unavailable" disabled hidden>
              {model.issue}
            </option>
          )}
          <ModelOptions choices={model.choices} warnings={model.warnings} />
        </ResolvedSelect>
        {model.canRetry && (
          <button type="button" className="shrink-0 p-1" aria-label="重新读取模型" onClick={model.retry}>
            <RefreshCw size={15} />
          </button>
        )}
      </div>
      {warning && (
        <small role="alert" className="col-span-full text-xs text-[var(--anx-error)]">
          {warning}
        </small>
      )}
    </>
  );
}
