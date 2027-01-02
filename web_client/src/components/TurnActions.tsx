import { useState } from 'react';
import { Copy, Pencil, RefreshCw } from 'lucide-react';
import type { AiChatMessage, AiTurn } from '../api/types';
import { useTextDraft } from '../api/useReadingDraft';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { MessageInput } from './MessageInput';

export type Resend = Pick<AiTurn, 'retryScope' | 'retryToolNames'> & {
  source: AiChatMessage;
  content: string;
  retryMessageId?: string;
  retryReadOnlyOf?: string;
  image: boolean;
  onSaved?: () => void;
};

export function confirmRetry(question: AiChatMessage, steps?: AiChatMessage['toolSteps'], originalRange?: string) {
  const image = question.images?.length === 1;
  // Older transcripts mark a short selection only on the saved answer.
  // Unanswered questions still retain the quoted passage in their body.
  const pdfPage = question.readingOrigin?.pdfImagePage;
  const quoted = question.selections?.length || question.selection || question.quotedSelection || (question.content.startsWith('「') && question.content.includes('」\n'));
  if (!originalRange && !image && !quoted && !pdfPage && !steps?.some(step => step.name !== 'assistant_progress')) return true;
  return confirm('将按当前模型和工具权限重新请求。' +
    (originalRange ? '将用原查询重查' + originalRange + '。' : '') +
    (image ? '本次会再次发送原图。' : '') +
    (pdfPage ? `原问题附带的 PDF 第 ${pdfPage} 页原图不会再次发送。` : '') +
    (quoted ? '请核对问题中的原选文。' : '') + '继续吗？');
}

export function TurnActions({
  message,
  sessionId,
  path,
  previous,
  disabled,
  retryQuestion,
  submit,
}: {
  message: AiChatMessage;
  sessionId: string;
  path: AiChatMessage[];
  previous?: AiChatMessage;
  disabled: boolean;
  retryQuestion?: string;
  submit: (turn: Resend) => Promise<void>;
}) {
  // Edits live outside the main composer. If the conversation moves while
  // this dialog covers it, preserve the edit and let the reader look first.
  const [editing, setEditing] = useState<{ through?: string }>();
  const changed = editing && editing.through !== path.at(-1)?.id;
  const [warning, setWarning] = useState('');
  const question = message.role === 'user' ? message : previous;
  const [copy, setCopy] = useState('复制');
  const last = path.at(-1)?.id === message.id;
  const [text, change, clear] = useTextDraft(message.content, 'edit-question', sessionId, message.id);
  const [includeImage, setIncluded] = useState(true);
  if (message.role === 'system') return null;
  const canEdit = message.role === 'user';
  const picture = question?.images?.length === 1;
  const missing = (question?.images?.length ?? 0) > 1 || !!question?.missingImage;
  const retry = picture ? '连同原图重新生成' : canEdit ? '重新发送' : '重新生成';
  const retryable = canEdit && last && retryQuestion === message.id;
  return (
    <>
      {canEdit && message.content && (
        <button
          type="button"
          className="flex min-h-8 items-center gap-1"
          title={copy}
          onClick={async () => {
            try {
              await navigator.clipboard.writeText(message.content);
              setCopy('已复制');
            } catch {
              setWarning('复制失败，请选中文字手动复制。');
            }
          }}
        >
          <Copy size={14} />
          {copy}
        </button>
      )}
      {!editing && warning && <small role="alert">{warning}</small>}
      {!missing && (!canEdit || retryable) && question?.role === 'user' && !!question.content.trim() && (
        <button
          type="button"
          className="flex min-h-8 items-center gap-1 opacity-80"
          disabled={disabled}
          onClick={() => {
            if (!confirmRetry(question, message.toolSteps)) return;
            void submit({
              source: question,
              content: question.content,
              retryMessageId: message.id,
              image: picture,
            });
          }}
          title={canEdit ? '重试本条消息' : '保留原回答，再生成一份'}
        >
          <RefreshCw size={14} />
          {retry}
        </button>
      )}
      {canEdit && (
        <button
          type="button"
          className="flex items-center gap-1"
          aria-label="编辑并重发"
          title="编辑并重发"
          disabled={disabled}
          onClick={() => {
            setWarning('');
            setEditing({ through: path.at(-1)?.id });
          }}
        >
          <Pencil size={15} />
          编辑并重发
        </button>
      )}
      {editing && (
        <ReferenceDialog title="编辑并重发" onClose={() => setEditing(undefined)}>
          <p className="mb-3 text-sm">修改后从这条问题开始新分支，保留原问题、回答和后续追问。</p>
          {message.readingOrigin?.pdfImagePage && (
            <p className="mb-2 text-sm">原问题附带的 PDF 第 {message.readingOrigin.pdfImagePage} 页原图不会再次发送。</p>
          )}
          <MessageInput
            scope={message.id}
            value={text}
            onChange={change}
            placeholder="编辑问题"
            disabled={disabled}
            editing
          />
          {picture && !missing && (
            <label className="my-2 flex gap-2">
              <input
                type="checkbox"
                checked={includeImage}
                onChange={(e) => setIncluded(e.currentTarget.checked)}
                disabled={disabled}
              />
              重新发送原图
            </label>
          )}
          {missing && <p>缺少原图或有多张图片，只重发文字。</p>}
          {changed ? (
            <p role="alert">会话有新消息。修改已保留，请关闭窗口核对后，再打开这条问题继续。</p>
          ) : (
            warning && <p role="alert">{warning}</p>
          )}
          <div className="mt-3 flex justify-end gap-4">
            <button
              type="button"
              disabled={disabled}
              onClick={() => {
                clear();
                change(message.content);
                setEditing(undefined);
              }}
            >
              放弃修改
            </button>
            <button
              type="button"
              className="rounded-full bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)]"
              disabled={disabled || changed || !text.trim()}
              onClick={async () => {
                let saved = false;
                await submit({
                  source: message,
                  content: text,
                  image: !missing && picture && includeImage,
                  onSaved: () => {
                    saved = true;
                    clear();
                    setEditing(undefined);
                  },
                });
                if (!saved) setWarning('未能发送。修改仍在此处，关闭后可核对会话。');
              }}
            >
              发送到新分支
            </button>
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}
