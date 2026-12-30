import { ArrowUp, Square, X } from 'lucide-react';
import type { ComponentProps, ReactNode, Ref } from 'react';
import { ChatImage, AttachedImage } from './ChatImage';
import { ChatReferences } from './ChatReferences';
import { ChatAdd } from './ChatMenu';
import { MessageInput } from './MessageInput';
import { SuggestedMemory } from './SuggestedMemory';
import type { useToolPermissions } from './ToolPermissions';
import './composer.css';

interface ComposerProps {
  book?: boolean;
  commands?: Ref<HTMLDivElement>;
  input: ComponentProps<typeof MessageInput>;
  disabled: boolean;
  streaming: boolean;
  stop?: () => Promise<void>;
  send: () => void;
  sessionId: string;
  permissions: ReturnType<typeof useToolPermissions>;
  quote?: string;
  removeQuote: () => void;
  refs: ComponentProps<typeof ChatReferences>['refs'];
  referencesDisabled: boolean;
  image: ComponentProps<typeof ChatImage>;
  imageScope: string;
  imageBusy: boolean;
  associated?: boolean;
  association: ReactNode;
  children: ReactNode;
}

// One visual input. Keep the picker, dialogs and tool controls outside the
// submission form so Enter inside a menu cannot accidentally send a message.
export function Composer({
  book,
  commands,
  input,
  disabled,
  streaming,
  stop,
  send,
  sessionId,
  permissions,
  quote,
  removeQuote,
  refs,
  referencesDisabled,
  image,
  imageScope,
  imageBusy,
  associated,
  association,
  children,
}: ComposerProps) {
  return (
    <div ref={commands} className="anx-composer">
      <div className="anx-composer-memory">
        <SuggestedMemory
          text={input.value}
          options={permissions.options}
          change={permissions.setOptions}
          sessionId={sessionId}
          disabled={referencesDisabled}
        />
      </div>
      <ChatReferences
        key={refs.scope}
        refs={refs}
        disabled={referencesDisabled}
        attachments={
          <>
            {quote && (
              <div className="anx-composer-quote">
                <span className="line-clamp-2 min-w-0">「{quote}」</span>
                <button type="button" aria-label="移除选文" onClick={removeQuote}>
                  <X size={15} />
                </button>
              </div>
            )}
            <AttachedImage draft={image.draft} disabled={imageBusy} />
          </>
        }
        add={(picker, attached) => (
          <ChatAdd attached={attached || !!image.draft.image || !!quote || !!associated}>
            {picker}
            <div className="anx-chat-menu-row">
              <ChatImage key={imageScope} {...image} />
            </div>
            {association}
          </ChatAdd>
        )}
      />
      <form
        className="anx-composer-form"
        onSubmit={(event) => {
          event.preventDefault();
          if (!disabled && !streaming) send();
        }}
      >
        <MessageInput {...input} />
        {streaming ? (
          <button
            type="button"
            className="anx-composer-send"
            aria-label={book ? '停止生成' : '停止'}
            title="停止生成"
            disabled={!stop}
            onClick={() => void stop?.()}
          >
            <Square size={15} fill="currentColor" />
          </button>
        ) : (
          <button
            type="submit"
            className="anx-composer-send"
            aria-label="发送"
            title="发送"
            data-testid={book ? 'inbook-ai-send-btn' : 'ai-chat-send-btn'}
            disabled={disabled}
          >
            <ArrowUp size={21} strokeWidth={2.5} />
          </button>
        )}
      </form>
      {children}
    </div>
  );
}
