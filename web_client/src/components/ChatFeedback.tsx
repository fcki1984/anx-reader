import { imageModelIssue } from '../api/chatDraftParts';
import type { ChatModel } from '../api/chatModel';
import { conversationTools, type SearchScope } from '../api/conversationTools';
import { sameSearchTarget } from '../api/searchEndpoint';
import type { AiChatMessage, CloudServicesConfig } from '../api/types';
import { ChatSettingsLink } from './ChatSettingsLink';
import { ToolSteps } from './ConversationDetails';
import type { TurnOptions } from './ReadingTools';
import type { AiItem } from './SettingsDirectory';

// Resolve local blockers from the current draft. They must disappear as soon
// as the picture, model or authorization changes, including in Settings.
export function ChatFeedback({
  error,
  steps,
  model,
  config,
  options,
  range,
  image,
  removeImage,
  stopSearch,
}: {
  error: string | null;
  steps?: AiChatMessage['toolSteps'];
  model: ChatModel;
  config?: CloudServicesConfig;
  options: TurnOptions;
  range: SearchScope;
  image?: string;
  removeImage: () => void;
  stopSearch: () => void;
}) {
  const picture = image && config && imageModelIssue(model.request, config);
  const tools = config && conversationTools(options, config, range);
  const web =
    typeof tools === 'string' &&
    options.webSearch !== undefined &&
    typeof conversationTools({ webSearch: options.webSearch }, config) === 'string';
  const issue = model.issue || picture || (typeof tools === 'string' ? tools : null);
  let settings: AiItem | undefined;
  if (model.issue) settings = !model.enabled || model.choices.length ? 'models' : 'providers';
  else if (picture) settings = 'models';
  else if (web)
    settings = sameSearchTarget(options.webSearch, config?.search?.baseUrl) ? 'webAgent' : 'search';
  else if (typeof tools === 'string') settings = 'bookAgent';
  if (!issue && !error && !steps?.length) return null;
  const loading = model.enabled && !config && !model.canRetry;
  return (
    <div
      role={loading ? 'status' : 'alert'}
      className="mx-auto mb-2 max-h-36 w-full max-w-3xl shrink-0 overflow-auto rounded-xl border border-[var(--anx-outline-variant)] px-3 py-1.5 text-sm [overflow-wrap:anywhere]"
    >
      {issue && <p>{issue}</p>}
      {error && error !== issue && <p>{error}</p>}
      <ToolSteps steps={steps} />
      {!loading && settings && (
        <div className="flex flex-wrap items-center gap-x-4 text-[var(--anx-primary)] [&>*]:inline-flex [&>*]:min-h-9 [&>*]:items-center">
          {web && (
            <button type="button" onClick={stopSearch}>
              关闭本会话联网
            </button>
          )}
          {picture && (
            <button type="button" onClick={removeImage}>
              移除附图
            </button>
          )}
          <ChatSettingsLink item={settings} />
        </div>
      )}
    </div>
  );
}
