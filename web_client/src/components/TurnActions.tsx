import { useState } from 'react';
import { Pencil, RefreshCw } from 'lucide-react';
import type { AiChatMessage } from '../api/types';
import { useTextDraft } from '../api/useReadingDraft';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { MessageInput } from './MessageInput';

export type Resend = {
  source: AiChatMessage;
  content: string;
  retryMessageId?: string;
  image: boolean;
  onSaved?: () => void;
};

export function TurnActions({
  message,
  sessionId,
  path,
  disabled,
  submit,
}: {
  message: AiChatMessage;
  sessionId: string;
  path: AiChatMessage[];
  disabled: boolean;
  submit: (turn: Resend) => Promise<void>;
}) {
  // Edits live outside the main composer. If the conversation moves while
  // this dialog covers it, preserve the edit and let the reader look first.
  const [editing, setEditing] = useState<{ through?: string }>();
  const changed = editing && editing.through !== path.at(-1)?.id;
  const [warning, setWarning] = useState('');
  const question = message.role === 'user' ? message : path.at(-2);
  const last = path.at(-1)?.id === message.id;
  const [text, change, clear] = useTextDraft(message.content, 'edit-question', sessionId, message.id);
  const [includeImage, setIncluded] = useState(true);
  if (!question || question.role !== 'user') return null;
  const canEdit = message.role === 'user';
  const picture = question.images?.length === 1;
  const missing = (question.images?.length ?? 0) > 1 || !!question.missingImage;
  const retry = picture ? '连同原图重新生成' : canEdit ? '重新发送' : '重新生成';
  if (!canEdit && !last) return null;
  return (
    <div className="flex items-center justify-end gap-3 text-xs">
      {!missing && last && !!question.content.trim() && (
        <button
          type="button"
          className="flex min-h-8 items-center gap-1 opacity-80"
          disabled={disabled}
          onClick={() =>
            void submit({
              source: question,
              content: question.content,
              retryMessageId: message.id,
              image: picture,
            })
          }
          title={canEdit ? '重试本条消息' : '保留原回答，再生成一份'}
        >
          <RefreshCw size={14} />
          {retry}
        </button>
      )}
      {canEdit && (
        <button
          type="button"
          className="grid size-8 place-items-center"
          aria-label="编辑并重发"
          title="编辑并重发"
          disabled={disabled}
          onClick={() => {
            setWarning('');
            setEditing({ through: path.at(-1)?.id });
          }}
        >
          <Pencil size={15} />
        </button>
      )}
      {editing && (
        <ReferenceDialog title="编辑并重发" onClose={() => setEditing(undefined)}>
          <p className="mb-3 text-sm">修改后会作为新消息发送，保留原对话。</p>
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
          {changed
            ? <p role="alert">会话有新消息。修改已保留，请关闭窗口核对后，再打开这条问题继续。</p>
            : warning && <p role="alert">{warning}</p>}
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
              作为新消息发送
            </button>
          </div>
        </ReferenceDialog>
      )}
    </div>
  );
}
