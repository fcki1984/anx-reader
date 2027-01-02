import { BookOpen, ExternalLink, MoreHorizontal, Sparkles } from 'lucide-react';
import { useId, useState, type ReactNode } from 'react';
import type { AiChatMessage, AiCitation } from '../api/types';
import { ChatFormatContext, defaultFormat, type ChatFormat } from './chatFormat';
import { ChatUsage, ReplyTiming } from './ChatUsage';
import { ChatCopy } from './ChatCopy';
import { ChatMenu } from './ChatMenu';
import { MessageExtras, ToolSteps } from './ConversationDetails';
import { InteractiveReply } from './InteractiveReply';
import { ReadingMarkdown } from './ReadingMarkdown';
import './chat-format.css';

function Citations({ entries, book, jump }: {
  entries: AiCitation[]; book: boolean; jump: (citation: AiCitation) => void;
}) {
  const [selected, select] = useState<number>();
  const id = useId();
  const current = selected != null ? entries[selected] : undefined;
  return <>
    <div className="anx-reply-references">
      {entries.map((c, i) => {
        const label = '[' + c.index + '] ' + [c.bookTitle, c.chapter].filter(Boolean).join(' · ');
        return <div key={i} className="anx-reply-reference">
          <button type="button" aria-label={'引用预览 ' + label} title={label}
            aria-expanded={selected === i} aria-controls={selected === i ? id : undefined}
            onClick={() => select(selected === i ? undefined : i)}>
            <BookOpen size={15} /><span>{label}</span>
          </button>
          <button type="button" aria-label={'定位原文 ' + label} title="定位原文"
            data-testid={(book ? 'inbook-' : '') + 'ai-citation-' + c.index} onClick={() => jump(c)}>
            <ExternalLink size={14} />
          </button>
        </div>;
      })}
    </div>
    {current && <div id={id} className="anx-reply-citation" key={selected}>
      <ReadingMarkdown text={current.excerpt || '这条引用没有可用摘录。'} book={book} preview />
    </div>}
  </>;
}

export function ChatBubble({
  message,
  display = defaultFormat,
  imagePreview,
  generating,
  extra,
  actions,
  versions,
  onJumpCitation,
  onPick,
  book = false,
  retryable = false,
}: {
  message: AiChatMessage;
  display?: ChatFormat;
  imagePreview?: string;
  generating?: boolean;
  extra?: ReactNode;
  actions?: ReactNode;
  versions?: ReactNode;
  onJumpCitation: (citation: AiCitation) => void;
  onPick?: (text: string) => void;
  book?: boolean;
  retryable?: boolean;
}) {
  const isUser = message.role === 'user';
  const assistant = message.role === 'assistant';
  const streaming = message.id === 'streaming';
  const menu = !streaming && actions && (
    <ChatMenu
      className={'anx-message-actions' + (message.interruption || retryable ? ' anx-retry' : '')}
      label={isUser ? '问题操作' : '回答操作'}
      icon={<MoreHorizontal size={19} />}
    >
      {actions}
    </ChatMenu>
  );
  return (
    <ChatFormatContext.Provider value={display}>
      <div data-chat-row={message.id} data-chat-role={message.role} className="anx-chat-row">
        {assistant && <div className="anx-reply-mark" aria-hidden><Sparkles size={17} /></div>}
        <div className="anx-chat-column">
          {assistant && message.model && <div className="anx-reply-name">{message.model}</div>}
          {assistant && <ReplyTiming usage={message.usage} />}
          <div data-chat-bubble="">
            {assistant && <ToolSteps steps={message.toolSteps}
              live={streaming && !message.interruption && (generating ?? true)} />}
            <div data-chat-content="" data-chat-answer={(assistant && !streaming) || undefined}>
              <InteractiveReply message={message} book={book} onPick={onPick} onCite={onJumpCitation} />
            </div>
            {message.usage?.chapterUnavailable ? (
              <small>本轮未能自动附上章节正文。请核对阅读位置或选中原文再问。</small>
            ) : message.usage?.chapterCharacters != null && message.usage.attachedCharacters != null &&
                message.usage.attachedCharacters < message.usage.chapterCharacters && (
              <small>受模型窗口限制，本轮自动附上了正文前 {message.usage.attachedCharacters} 字，共 {message.usage.chapterCharacters} 字。</small>
            )}
            {!!message.usage?.trimmedMessages && (
              <small>本轮窗口不足，已跳过最早的 {message.usage.trimmedMessages} 条历史消息。原文仍保存在会话中。</small>
            )}
            <MessageExtras message={message} imagePreview={imagePreview} />
            {(message.memoryCount ?? 0) > 0 && <small>已附带 {message.memoryCount} 条记忆</small>}
            {extra}
            {message.interruption && (
              <small>
                {message.interruption === 'stopped'
                  ? '已停止'
                  : message.usage?.outputLimited ? '模型达到输出上限，回复未完成'
                  : message.usage?.contextLimited ? '模型达到上下文上限，回复未完成' : '生成中断'}
                {message.content.trim() && ' · 已保留部分回复'}
              </small>
            )}
            {assistant && !!message.citations?.length && (
              <Citations entries={message.citations} book={book} jump={onJumpCitation} />
            )}
            {versions && <div className="flex justify-end">{versions}</div>}
          </div>
          {assistant && !streaming && <div className="anx-reply-actions">
            {!!message.content && <ChatCopy text={message.content} />}
            <ChatUsage usage={message.usage} />
            {menu}
          </div>}
        </div>
        {isUser && menu && <div className="flex w-9 shrink-0 items-end">{menu}</div>}
      </div>
    </ChatFormatContext.Provider>
  );
}
