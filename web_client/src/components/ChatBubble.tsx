import { BookOpen, ExternalLink, MoreHorizontal } from 'lucide-react';
import type { AiChatMessage, AiCitation, AiTurn } from '../api/types';
import { ChatUsage } from './ChatUsage';
import { CompressionFacts } from './CompressionFacts';
import { ChatMenu } from './ChatMenu';
import { MessageExtras, ToolSteps } from './ConversationDetails';
import { InteractiveReply } from './InteractiveReply';
import { ReadingMarkdown } from './ReadingMarkdown';

// The disclosure sits beside the bubble. No hidden toolbar or usage row
// contributes to the text's height, even in a narrow reader panel.
export function ChatBubble({
  message,
  imagePreview,
  after,
  messages,
  jump,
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
  after?: AiTurn['compaction'];
  messages?: AiChatMessage[];
  jump?: (id: string) => void;
  imagePreview?: string;
  generating?: boolean;
  extra?: React.ReactNode;
  actions?: React.ReactNode;
  versions?: React.ReactNode;
  onJumpCitation: (citation: AiCitation) => void;
  onPick?: (text: string) => void;
  book?: boolean;
  retryable?: boolean;
}) {
  const isUser = message.role === 'user';
  const streaming = message.id === 'streaming';
  return (
    <div
      data-chat-row={message.id}
      data-chat-role={message.role}
      className={'flex min-w-0 items-stretch gap-1 ' + (isUser ? 'justify-end' : '')}
    >
      <div
        data-chat-bubble=""
        className="min-w-0 max-w-[calc(100%-2.5rem)] rounded-2xl border px-3 py-2 leading-relaxed [overflow-wrap:anywhere]"
        style={{
          backgroundColor: isUser ? 'var(--anx-primary-container)' : 'var(--anx-surface-container)',
          color: isUser ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
          borderColor: isUser ? 'transparent' : 'var(--anx-outline-variant)',
        }}
      >
        {message.role === 'assistant' && (
          <ToolSteps
            steps={message.toolSteps}
            live={streaming && !message.interruption && (generating ?? true)}
          />
        )}
        <div data-chat-content="" data-chat-answer={(!isUser && !streaming) || undefined}>
          {streaming ? (
            <ReadingMarkdown text={message.content} book={book} />
          ) : (
            <InteractiveReply message={message} book={book} onPick={onPick} onCite={onJumpCitation} />
          )}
        </div>
        <CompressionFacts report={message.usage?.compaction} after={after} messages={messages} jump={jump} />
        {message.usage?.chapterUnavailable ? (
          <small className="block">本轮未能自动附上章节正文。请核对阅读位置或选中原文再问。</small>
        ) : message.usage?.chapterCharacters != null && message.usage.attachedCharacters != null &&
            message.usage.attachedCharacters < message.usage.chapterCharacters && (
          <small className="block">受模型窗口限制，本轮自动附上了正文前 {message.usage.attachedCharacters} 字，共 {message.usage.chapterCharacters} 字。</small>
        )}
        {!!message.usage?.trimmedMessages && (
          <small className="block">本轮窗口不足，已跳过最早的 {message.usage.trimmedMessages} 条历史消息。原文仍保存在会话中。</small>
        )}
        <MessageExtras message={message} imagePreview={imagePreview} />
        {(message.memoryCount ?? 0) > 0 && <small className="block">已附带 {message.memoryCount} 条记忆</small>}
        {extra}
        {message.interruption && (
          <small className="block">
            {message.interruption === 'stopped'
              ? '已停止'
              : message.usage?.outputLimited ? '模型达到输出上限，回复未完成'
              : message.usage?.contextLimited ? '模型达到上下文上限，回复未完成' : '生成中断'}
            {message.content.trim() && ' · 已保留部分回复'}
          </small>
        )}
        {!isUser && !!message.citations?.length && (
          <div
            className="mt-2 space-y-1.5 border-t pt-2"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            {!book && <div className="text-xs font-medium opacity-70">出处 · 点击预览</div>}
            <div className="flex flex-wrap gap-1.5">
              {message.citations.map((c) => (
                <button
                  key={c.index + '-' + c.locator}
                  type="button"
                  data-testid={(book ? 'inbook-' : '') + 'ai-citation-' + c.index}
                  onClick={() => onJumpCitation(c)}
                  className="flex max-w-full items-center gap-1 rounded-xl border px-2 py-1 text-left text-xs"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: 'var(--anx-outline-variant)',
                  }}
                  title={c.excerpt}
                >
                  <BookOpen size={12} className="shrink-0 text-[var(--anx-primary)]" />
                  <span>[{c.index}]</span>
                  <span className="truncate">
                    {c.bookTitle && !book ? '《' + c.bookTitle + '》· ' : ''}
                    {c.chapter || '定位'}
                  </span>
                  <ExternalLink size={11} className="shrink-0 opacity-60" />
                </button>
              ))}
            </div>
          </div>
        )}
        {versions && <div className="flex justify-end">{versions}</div>}
      </div>
      {!streaming && actions && (
        <div className="flex w-9 shrink-0 items-end">
          <ChatMenu
            className={'anx-message-actions' + (message.interruption || retryable ? ' anx-retry' : '')}
            label={isUser ? '问题操作' : '回答操作'}
            icon={<MoreHorizontal size={19} />}
          >
            {actions}
            <ChatUsage model={message.model} usage={message.usage} />
          </ChatMenu>
        </div>
      )}
    </div>
  );
}
