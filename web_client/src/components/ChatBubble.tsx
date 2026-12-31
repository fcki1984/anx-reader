import { useState } from 'react';
import { MemoryPreview } from './MemoryPreview';
import { BookOpen, ExternalLink, MoreHorizontal } from 'lucide-react';
import type { AiChatMessage, AiCitation, RequestUsage } from '../api/types';
import { ChatMenu } from './ChatMenu';
import { MessageExtras, ToolSteps } from './ConversationDetails';
import { InteractiveReply } from './InteractiveReply';
import { ReadingMarkdown } from './ReadingMarkdown';

function cacheLabel({ inputTokens: input, cacheReadTokens: cached }: RequestUsage) {
  if (cached == null) return '缓存命中 未提供';
  const ratio = input && input >= cached ? '（' + ((100 * cached) / input).toFixed(1) + '%）' : '';
  const missing = input != null && input >= cached ? ' · 未命中 ' + (input - cached) + ' tokens' : '';
  return '缓存命中 ' + cached + ' tokens' + ratio + missing;
}

function Usage({ message: { model, usage } }: { message: AiChatMessage }) {
  if (!model && !usage) return null;
  const requests = Array.isArray(usage?.requests) ? usage.requests.filter(Boolean) : [];
  const searchRequests = Array.isArray(usage?.searchRequests) ? usage.searchRequests.filter(Boolean) : [];
  const count = usage?.requestCount ?? requests.length;
  const single = count === 1 && requests.length === 1 ? { ...usage, ...requests[0] } : usage;
  const { inputTokens: input, outputTokens: output, cacheReadTokens: cached } = single ?? {};
  const complete =
    count > 1 &&
    requests.length === count &&
    requests.every(
      (call) =>
        call.inputTokens != null &&
        call.cacheReadTokens != null &&
        call.cacheReadTokens >= 0 &&
        call.inputTokens >= call.cacheReadTokens,
    );
  return (
    <details aria-label="模型用量" className="text-sm">
      <summary className="cursor-pointer rounded-lg px-3 py-2">用量</summary>
      <div className="grid gap-1 px-3 py-1 text-[var(--anx-on-surface-variant)]">
        {model && (
          <span>
            {searchRequests.length ? '主模型' : '模型'} · {model}
          </span>
        )}
        {count > 1 ? (
          <>
            <span>主模型本轮共 {count} 次请求</span>
            {input != null && <span>输入合计 {input} tokens</span>}
            {!complete && <span>本轮缓存命中 未提供完整计数</span>}
            {complete && (
              <span>
                本轮
                {cacheLabel({
                  inputTokens: requests.reduce((n, call) => n + (call.inputTokens ?? 0), 0),
                  cacheReadTokens: requests.reduce((n, call) => n + (call.cacheReadTokens ?? 0), 0),
                })}
              </span>
            )}
            {output != null && <span>输出合计 {output} tokens</span>}
            {requests.map((call) => (
              <div key={call.request} className="border-t border-[var(--anx-outline-variant)] py-1">
                <strong>{call.request === 1 ? '首次请求' : '第 ' + call.request + ' 次请求'}</strong>
                <div>
                  输入 {call.inputTokens ?? '未提供'} · 输出 {call.outputTokens ?? '未提供'}
                </div>
                <div>{cacheLabel(call)}</div>
              </div>
            ))}
            {!requests.length && <span>分次用量未提供</span>}
          </>
        ) : input == null && output == null && cached == null ? (
          <span>服务未提供用量</span>
        ) : (
          <>
            {count === 1 && <span>主模型本轮共 1 次请求</span>}
            <span>输入 {input == null ? '未提供' : input + ' tokens'}</span>
            {output != null && <span>输出 {output} tokens</span>}
            <span>{cacheLabel(single ?? {})}</span>
          </>
        )}
        {searchRequests.map((call) => (
          <div className="border-t border-[var(--anx-outline-variant)] py-1" key={call.request}>
            <strong>
              {call.task === 'web' ? '联网搜索' : call.task === 'additional' ? '另选书籍检索' : '书内检索'}
              子代理 · {call.model}
            </strong>
            <div>
              输入 {call.inputTokens ?? '未提供'} · 输出 {call.outputTokens ?? '未提供'}
            </div>
            <div>{cacheLabel(call)}</div>
          </div>
        ))}
      </div>
    </details>
  );
}

// The disclosure sits beside the bubble. No hidden toolbar or usage row
// contributes to the text's height, even in a narrow reader panel.
export function ChatBubble({
  message,
  imagePreview,
  generating,
  extra,
  actions,
  versions,
  onJumpCitation,
  onPick,
  book = false,
  retryable = false,
  memorySession,
}: {
  message: AiChatMessage;
  imagePreview?: string;
  generating?: boolean;
  extra?: React.ReactNode;
  actions?: React.ReactNode;
  versions?: React.ReactNode;
  onJumpCitation: (citation: AiCitation) => void;
  onPick?: (text: string) => void;
  book?: boolean;
  retryable?: boolean;
  memorySession?: string;
}) {
  const [menuOpen, setMenuOpen] = useState(false);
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
        <div data-chat-answer={(!isUser && !streaming) || undefined}>
          {streaming ? (
            <ReadingMarkdown text={message.content} book={book} />
          ) : (
            <InteractiveReply message={message} book={book} onPick={onPick} onCite={onJumpCitation} />
          )}
        </div>
        <MessageExtras message={message} imagePreview={imagePreview} />
        {message.memoryCount !== undefined && <small className="block">已附带 {message.memoryCount} 条记忆</small>}
        {extra}
        {message.interruption && (
          <small className="block">
            {message.interruption === 'stopped' ? '已停止' : '生成中断'}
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
            onOpen={setMenuOpen}
            label={isUser ? '问题操作' : '回答操作'}
            icon={<MoreHorizontal size={19} />}
          >
            {actions}
            {menuOpen && memorySession && (!isUser || retryable) && (
              <MemoryPreview sessionId={memorySession} retryMessageId={message.id} />
            )}
            <Usage message={message} />
          </ChatMenu>
        </div>
      )}
    </div>
  );
}
