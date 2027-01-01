import { ArrowUp, BookOpen, ChevronRight, Maximize2, Quote, Square, X } from 'lucide-react';
import { useEffect, useLayoutEffect, useRef, useState, type ComponentProps, type ReactNode } from 'react';
import { OtherBookTools } from './OtherBookTools';
import { ChatImage, AttachedImage } from './ChatImage';
import { ChatReferences } from './ChatReferences';
import { ChatAdd } from './ChatMenu';
import { MessageInput } from './MessageInput';
import type { useToolPermissions } from './ToolPermissions';
import type { DraftQuote } from '../api/chatDraftParts';
import type { usePdfOriginal } from '../api/pdfOriginal';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import './composer.css';

interface ComposerProps {
  book?: boolean;
  input: ComponentProps<typeof MessageInput>;
  disabled: boolean;
  streaming: boolean;
  stop?: () => Promise<void>;
  send: () => void;
  permissions: ReturnType<typeof useToolPermissions>;
  quotes: DraftQuote[];
  removeQuote: (index: number) => void;
  jumpToQuote?: (locator: string) => void;
  previewSource?: (quote: DraftQuote, index: number) => void;
  continueSelecting?: () => void;
  refs: ComponentProps<typeof ChatReferences>['refs'];
  referencesDisabled: boolean;
  image: ComponentProps<typeof ChatImage>;
  pdf?: ReturnType<typeof usePdfOriginal>;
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
  quotes,
  jumpToQuote,
  previewSource,
  continueSelecting,
  removeQuote,
  refs,
  referencesDisabled,
  image,
  pdf,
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
  const hasQuotes = quotes.length > 0;
  const bookLabel = (
    <>
      <BookOpen size={15} className="shrink-0" aria-hidden="true" />
      <strong className={hasQuotes ? 'truncate' : 'min-w-0'}>本书《{bookTitle}》</strong>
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
            {bookTitle && (!library || hasQuotes) && (
              openBook ? (
                <button
                  type="button"
                  className="anx-composer-book hover:underline"
                  title={`打开阅读《${bookTitle}》`}
                  onClick={openBook}
                >
                  {bookLabel}
                  <ChevronRight size={14} className="shrink-0" aria-hidden="true" />
                </button>
              ) : (
                <span className="anx-composer-book" title={bookTitle}>
                  {bookLabel}
                  {hasQuotes && continueSelecting && (
                    <button type="button" className="shrink-0 underline" onClick={continueSelecting}
                      title="回到书中，选中另一段再点「问 AI」即可一起提问">
                      继续选文
                    </button>
                  )}
                </span>
              )
            )}
            {quotes.map(({ text, cfi, chapter, source }, index) => (
              <SelectedPassage key={JSON.stringify([index, cfi])}
                title={source ? undefined : bookTitle}
                source={source ? ['《' + source.bookTitle + '》', chapter].filter(Boolean).join(' · ') : chapter}
                text={text}
                position={quotes.length > 1 ? `${index + 1}/${quotes.length}` : undefined}
                jump={source && previewSource ? () => previewSource(quotes[index], index)
                  : cfi && jumpToQuote ? () => jumpToQuote(cfi) : undefined}
                remove={() => removeQuote(index)}
                busy={streaming}
              />
            ))}
            <AttachedImage draft={image.draft} disabled={imageBusy} />
            {pdf?.page && (
              <div className="anx-composer-quote" data-pdf-original="">
                <span className="min-w-0">
                  本轮原图 · 第 {pdf.page} 页
                  {pdf.issue ? (
                    <small role="alert" className="block">{pdf.issue}</small>
                  ) : ' · ' + pdf.destination}
                </span>
                <button type="button" aria-label="移除 PDF 原图" disabled={imageBusy} onClick={pdf.remove}>
                  <X size={15} />
                </button>
              </div>
            )}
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
              selected.map((item) => (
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
              ))
            )}
          </>
        }
        add={(picker, attached) => (
          <ChatAdd attached={attached || !!image.draft.image || hasQuotes || !!associated || !!selected.length}>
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
              <ChatImage key={imageScope} {...image} disabled={image.disabled || !!pdf?.page} />
            </div>
            {pdf && (
              <PdfOriginalPicker
                key={JSON.stringify([pdf.scope, pdf.current])}
                pdf={pdf}
                disabled={referencesDisabled || image.disabled || image.draft.reading}
                hasImage={!!image.draft.image}
              />
            )}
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
          if (!disabled && !streaming && !pdf?.issue) send();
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
            disabled={disabled || !!pdf?.issue}
          >
            <ArrowUp size={21} strokeWidth={2.5} />
          </button>
        )}
      </form>
      {children}
    </div>
  );
}

function SelectedPassage({
  title,
  source,
  text,
  position,
  jump,
  busy,
  remove,
}: {
  title?: string;
  source?: string;
  text: string;
  position?: string;
  jump?: () => void;
  busy: boolean;
  remove: () => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const passage = useRef<HTMLElement>(null);
  const label = position ? '选文 ' + position : '选文';
  useLayoutEffect(() => {
    // A previous attachment may have been scrolled into view in this draft.
    const materials = passage.current?.closest('.anx-composer-references');
    if (materials) materials.scrollTop = 0;
  }, [text, source]);
  return (
    <section ref={passage} className="anx-composer-selection" aria-label={'本轮' + label}>
      <div className="anx-selection-heading">
        <Quote size={14} aria-hidden="true" />
        <span className="truncate" title={source}>
          {label}{source && ' · ' + source}
        </span>
        <button
          type="button"
          aria-label={'展开' + label}
          aria-haspopup="dialog"
          onClick={() => setExpanded(true)}
        >
          <Maximize2 size={13} aria-hidden="true" />展开
        </button>
        {jump && <button type="button" aria-label={'返回' + label + '原文'} onClick={jump}>原文</button>}
        <button type="button" aria-label={'移除' + label} onClick={remove} disabled={busy}>
          <X size={15} aria-hidden="true" />移除
        </button>
      </div>
      <blockquote className="anx-selection-text">{text}</blockquote>
      {expanded && (
        <ReferenceDialog title="选文全文" guardReaderTouch onClose={() => setExpanded(false)}>
          <div className="anx-selection-full" tabIndex={0} role="region" aria-label="选文内容">
            {title && <strong>《{title}》</strong>}
            {source && <p>{source}</p>}
            <blockquote>{text}</blockquote>
          </div>
        </ReferenceDialog>
      )}
    </section>
  );
}

function PdfOriginalPicker({ pdf, disabled, hasImage }: {
  pdf: NonNullable<ComposerProps['pdf']>;
  disabled: boolean;
  hasImage: boolean;
}) {
  const [value, setValue] = useState(String(pdf.page ?? pdf.current ?? ''));
  const page = Number(value);
  const issue = hasImage ? '请先移除对话附图。' : pdf.issueFor(page);
  return (
    <fieldset disabled={disabled} className="grid min-w-0 gap-1 border-t border-[var(--anx-outline-variant)] pt-2 [overflow-wrap:anywhere]">
      <label className="flex flex-wrap items-center gap-2">
        PDF 原图
        <input
          type="number"
          min={1}
          max={pdf.pageCount}
          inputMode="numeric"
          aria-label="PDF 实际页码"
          placeholder="实际页码"
          className="h-9 w-24 rounded-lg border px-2"
          value={value}
          onChange={event => setValue(event.target.value)}
        />
        {pdf.current && page !== pdf.current && (
          <button type="button" className="min-h-9 underline" onClick={() => setValue(String(pdf.current))}>
            回到本页
          </button>
        )}
      </label>
      {issue ? <small>{issue}</small> : (
        <small>发送时将《{pdf.title}》第 {page} 页原图和本页文字交给 {pdf.destination}。原图仅用于本轮，不存入对话。</small>
      )}
      <button
        type="button"
        disabled={!!issue}
        className="min-h-9 text-left text-[var(--anx-primary)] disabled:opacity-50"
        onClick={event => {
          pdf.attach(page);
          event.currentTarget.closest('.anx-chat-add')?.removeAttribute('open');
        }}
      >
        {pdf.page ? '更换本轮原图' : '本轮附上原图'}
      </button>
    </fieldset>
  );
}
