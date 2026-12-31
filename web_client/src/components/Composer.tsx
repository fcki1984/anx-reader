import { ArrowUp, BookOpen, ChevronRight, Square, X } from 'lucide-react';
import { useEffect, useState, type ComponentProps, type ReactNode } from 'react';
import { OtherBookTools } from './OtherBookTools';
import { ChatImage, AttachedImage } from './ChatImage';
import { ChatReferences } from './ChatReferences';
import { ChatAdd } from './ChatMenu';
import { MessageInput } from './MessageInput';
import type { useToolPermissions } from './ToolPermissions';
import './composer.css';

interface ComposerProps {
  book?: boolean;
  input: ComponentProps<typeof MessageInput>;
  disabled: boolean;
  streaming: boolean;
  stop?: () => Promise<void>;
  send: () => void;
  permissions: ReturnType<typeof useToolPermissions>;
  quote?: string;
  removeQuote: () => void;
  refs: ComponentProps<typeof ChatReferences>['refs'];
  referencesDisabled: boolean;
  image: ComponentProps<typeof ChatImage>;
  imageScope: string;
  imageBusy: boolean;
  associated?: boolean;
  bookTitle?: string;
  openBook?: () => void;
  library?: boolean;
  leaveLibrary?: () => void;
  association: ReactNode;
  children: ReactNode;
}

// One visual input. Keep the picker, dialogs and tool controls outside the
// submission form so Enter inside a menu cannot accidentally send a message.
export function Composer({
  book,
  input,
  disabled,
  streaming,
  stop,
  send,
  permissions,
  quote,
  removeQuote,
  refs,
  referencesDisabled,
  image,
  imageScope,
  imageBusy,
  associated,
  bookTitle,
  openBook,
  library = false,
  leaveLibrary,
  association,
  children,
}: ComposerProps) {
  const [bookPicker, setBookPicker] = useState<string>();
  const { options, change } = permissions;
  const bookLabel = (
    <>
      <BookOpen size={15} className="shrink-0" aria-hidden="true" />
      <strong className="truncate">本书《{bookTitle}》</strong>
    </>
  );
  const selected = library ? [] : (options.otherBooks ?? []);
  const searching = options.searchBook || options.searchNotes;
  useEffect(() => {
    if (!searching || referencesDisabled || bookPicker !== refs.scope) setBookPicker(undefined);
  }, [searching, referencesDisabled, refs.scope, bookPicker]);
  return (
    <div className="anx-composer">
      <ChatReferences
        key={refs.scope}
        refs={refs}
        disabled={referencesDisabled}
        attachments={
          <>
            {library ? (
              <div className="anx-composer-quote">
                <span>全库{!searching && ' · 搜索已关'}</span>
                <button
                  type="button"
                  aria-label="退出全库范围"
                  disabled={referencesDisabled}
                  onClick={leaveLibrary}
                >
                  <X size={15} />
                </button>
              </div>
            ) : (
              <>
                {bookTitle && (openBook ? (
                  <button type="button" className="anx-composer-book hover:underline"
                    title={`打开阅读《${bookTitle}》`} onClick={openBook}>
                    {bookLabel}
                    <ChevronRight size={14} className="shrink-0" aria-hidden="true" />
                  </button>
                ) : (
                  <span className="anx-composer-book" title={bookTitle}>
                    {bookLabel}
                  </span>
                ))}
                {selected.map((item) => (
                  <div className="anx-composer-quote" key={item.bookKey}>
                    <span
                      className="max-w-44 truncate"
                      title={[item.title, item.detail].filter(Boolean).join(' · ')}
                    >
                      本轮 · 《{item.title}》{item.detail && ' · ' + item.detail}
                    </span>
                    <button
                      type="button"
                      aria-label={'移除《' + item.title + '》' + (item.detail ?? '')}
                      disabled={referencesDisabled}
                      onClick={() =>
                        change({ ...options, otherBooks: selected.filter((book) => book !== item) })
                      }
                    >
                      <X size={15} />
                    </button>
                  </div>
                ))}
              </>
            )}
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
          <ChatAdd attached={attached || !!image.draft.image || !!quote || !!associated || !!selected.length}>
            <button
              type="button"
              className="flex items-center gap-1 py-1.5 text-[var(--anx-primary)] disabled:opacity-60"
              disabled={referencesDisabled || !searching}
              onClick={(event) => {
                event.currentTarget.closest('details')?.removeAttribute('open');
                setBookPicker(refs.scope);
              }}
            >
              <BookOpen size={15} />
              选书
            </button>
            {!searching && <small>选书前请先开启「书内搜索」或「搜索笔记」。</small>}
            {picker}
            <div className="anx-chat-menu-row">
              <ChatImage key={imageScope} {...image} />
            </div>
            {association}
          </ChatAdd>
        )}
      />
      {bookPicker === refs.scope && !referencesDisabled && searching && (
        <OtherBookTools
          current={refs.book}
          selected={selected}
          library={library}
          close={() => setBookPicker(undefined)}
          change={(otherBooks) => {
            if (otherBooks.length && library) leaveLibrary?.();
            change({ ...options, otherBooks });
          }}
        />
      )}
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
