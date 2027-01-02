import { ChevronRight, SquarePen } from 'lucide-react';
import { configuredLabel } from '../api/optionalModels';
import { useState } from 'react';
import { useNativeHost } from '../nativeHost';
import { ReadingProposals } from './ReadingProposals';
import { ReadingVisualization } from './ReadingVisualization';
import { libraryStorageKey, libraryUrl, requestJson } from '../api/client';
import { requireScene, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useQueryClient } from '@tanstack/react-query';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { chatTags } from './SessionManagement';
import type { AiChatMessage, AiSession, CloudServicesConfig } from '../api/types';

export function BranchPicker({
  session,
  tip,
  onSelect,
  disabled,
}: {
  session?: AiSession | null;
  tip?: number;
  onSelect: (tip: number) => void;
  disabled: boolean;
}) {
  if (!session?.leaves?.length) return null;
  return (
    <label className="flex items-center gap-2 text-sm">
      分支
      <select
        aria-label="对话分支"
        disabled={disabled}
        className="max-w-[min(60vw,16rem)] rounded-lg border p-1.5"
        style={{ background: 'var(--anx-surface)' }}
        value={tip ?? session.messages.length - 1}
        onChange={(e) => onSelect(Number(e.target.value))}
      >
        {session.leaves.map((i, n) => (
          <option key={i} value={i}>
            {n + 1} · {session.messages[i]?.content.slice(0, 32) || '附图或工具记录'}
          </option>
        ))}
      </select>
    </label>
  );
}

export function ConversationReview({ onContinue }: { onContinue: () => void }) {
  return (
    <div role="alert" className="mx-3 shrink-0 text-[13px]">
      其他设备更新了会话，请核对后
      <button type="button" className="py-1.5 underline" onClick={onContinue}>
        沿当前显示的分支继续
      </button>
    </div>
  );
}

function Attachment({ src, draft = false }: { src: string; draft?: boolean }) {
  const embedded = useNativeHost();
  const [failed, setFailed] = useState(false);
  const [preview, show] = useState<'fit' | 'original'>();
  if (failed) return <small>附图暂时不可用，请刷新对话重试。</small>;
  const thumbnail = (
    <img
      src={src}
      loading={draft ? undefined : 'lazy'}
      alt="对话附图"
      onError={() => setFailed(true)}
      className="my-2 max-h-56 max-w-full rounded-lg object-contain"
    />
  );
  if (!embedded) return draft ? thumbnail : (
    <a href={src} target="_blank" rel="noopener noreferrer">{thumbnail}</a>
  );

  // The attachment belongs to the current WebView login. Keep both the
  // authenticated image and any unsent preview in this document.
  const full = preview === 'original';
  return (
    <>
      <button
        type="button"
        className="block min-h-12 min-w-12 max-w-full"
        aria-label="查看对话附图"
        aria-haspopup="dialog"
        onClick={() => show('fit')}
      >
        {thumbnail}
      </button>
      {preview && (
        <ReferenceDialog title="对话附图" guardReaderTouch onClose={() => show(undefined)}>
          <div className="min-h-0 overflow-auto overscroll-contain">
            <button
              type="button"
              className={full ? 'block w-max cursor-zoom-out' : 'block w-full cursor-zoom-in'}
              aria-label={full ? '适应窗口' : '查看原图'}
              onClick={() => show(full ? 'fit' : 'original')}
            >
              <img
                src={src}
                alt="对话附图"
                className={full ? 'max-w-none' : 'mx-auto max-h-[65dvh] max-w-full object-contain'}
                onError={() => setFailed(true)}
              />
            </button>
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}

export function TurnResults({
  session,
  message,
  grants = [],
  disabled,
  onApplied,
  onDraft,
}: {
  session?: AiSession | null;
  message: AiChatMessage;
  grants?: string[];
  disabled: boolean;
  onApplied: () => void;
  onDraft: (text: string) => void;
}) {
  if (
    !session?.revision ||
    message.role !== 'assistant' ||
    (!message.visualization && !message.proposals?.length)
  )
    return null;
  const position = session.messages.findIndex((m) => m.id === message.id);
  if (position < 0) return null;
  const revision = session.revision;
  const view = message.visualization;
  const extra = view && typeof view === 'object' && 'additionalViews' in view && Array.isArray(view.additionalViews)
    ? view.additionalViews : [];
  const allowed = grants.includes('render_visualization') && !disabled;
  return (
    <>
      {[view, ...extra].map((item, index) => item && typeof item === 'object' ? (
        <ReadingVisualization
          key={index}
          sessionId={session.id}
          revision={revision}
          position={position}
          viewIndex={extra.length ? index : undefined}
          citations={message.citations}
          view={allowed ? item : { ...item, available: false }}
          onDraft={onDraft}
        />
      ) : null)}
      {message.proposals?.length ? (
        <ReadingProposals
          sessionId={session.id}
          revision={session.revision}
          bookKey={session.bookKey ?? undefined}
          proposals={message.proposals}
          grants={grants}
          disabled={disabled}
          onApplied={onApplied}
        />
      ) : null}
    </>
  );
}

export { ToolSteps } from './ToolSteps';

export function MessageExtras({ message: m, imagePreview }: {
  message: AiChatMessage; imagePreview?: string;
}) {
  return (
    <>
      {imagePreview ? (
        <Attachment key={m.id} src={imagePreview} draft />
      ) : m.images?.map((ref) => {
        const params = new URLSearchParams(Object.entries(ref).map(([key, v]) => [key, String(v)]));
        const src = libraryUrl('/api/ai/attachment?' + params.toString());
        return <Attachment key={src} src={src} />;
      })}
      {m.missingImage && <small>此附图未上传，请在原设备查看。</small>}
    </>
  );
}

export function SessionDetails({
  session, config, tip, pinnedLabels, onSave, onRevision, disabled, inMenu,
}: {
  inMenu?: boolean;
  session: AiSession;
  pinnedLabels: string[];
  config?: CloudServicesConfig;
  tip?: number;
  onSave: (s: AiSession) => Promise<{seq: number}>;
  onRevision: (seq: number) => void;
  disabled: boolean;
}) {
  const client = useQueryClient();
  const [library] = useState(() => libraryStorageKey('chat-maintenance'));
  const titleEnabled = useSceneEnabled('title');
  const [editing, setEditing] = useState<AiSession>();
  const [title, setTitle] = useState('');
  const [tags, setTags] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  if (!editing)
    return (
      <button
        type="button"
        className="text-sm"
        disabled={disabled}
        onClick={() => {
          setError('');
          setEditing(session);
          setTitle(session.customTitle || session.title || '');
          setTags(chatTags(session).join('，'));
        }}
      >
        {inMenu && <SquarePen />}标题与标签{inMenu && <ChevronRight className="ml-auto" />}
      </button>
    );
  const stale = editing.revision !== session.revision;
  const titleChanged = title.trim() !== (editing.customTitle || editing.title || '');
  const tagsChanged = tags !== chatTags(editing).join('，');
  const dirty = titleChanged || tagsChanged;
  const route = config?.ai.scenes?.title;
  const provider = config?.ai.providers.find(p => p.id === route?.id);
  const titleModel = configuredLabel(config?.ai, route);
  const destination = route && provider?.baseUrl && config?.revision != null ? {
    ...route, baseUrl: provider.baseUrl,
    protocol: provider.modelProtocols?.[route.model] ?? provider.protocol, revision: config.revision,
  } : null;
  const fields = editing.customTitle ? '标签' : editing.customTags ? '标题' : '标题和标签';
  const save = async (action: 'save' | 'reset' | 'generate') => {
    if (editing.readOnly || session.readOnly || busy || disabled || stale || library !== libraryStorageKey('chat-maintenance')) return;
    if (action === 'generate') {
      if (!destination || !window.confirm(
        `请确认生成${fields}\n${provider?.name} · ${titleModel ?? destination.model}\n${destination.baseUrl}\n\n将发送当前分支的首轮问题和回答，排除选文和附件。超出模型窗口时取首尾并标明省略。可能产生费用。手动填写的内容会保留。`,
      )) return;
    }
    setBusy(true);
    setError('');
    try {
      if (action === 'generate') requireScene('title');
      const result = action === 'save' ? await onSave({
        ...editing,
        ...(titleChanged ? {customTitle: title.trim()} : {}),
        ...(tagsChanged ? {customTags: tags.split(/[,，、]/).map(s => s.trim()).filter(Boolean)} : {}),
      }) : await requestJson<{seq:number}>('/api/ai/maintenance/title', {
        method: 'POST',
        body: JSON.stringify({
          id: editing.id, revision: editing.revision, action,
          ...(action === 'generate' ? {confirmed:true, fullTurn:true, destination, tip: tip ?? editing.messages.length - 1} : {}),
        }),
      });
      if (library !== libraryStorageKey('chat-maintenance')) return;
      onRevision(result.seq);
      setEditing(undefined);
    } catch (e) {
      setError((e instanceof Error ? e.message : '操作未完成。') + ' 输入已保留，请核对后重试。');
      void client.invalidateQueries({queryKey:['servicesConfig']});
    } finally {
      if (library === libraryStorageKey('chat-maintenance')) {
        void client.invalidateQueries({queryKey:['aiSessions']});
        setBusy(false);
      }
    }
  };
  return (
    <ReferenceDialog title="标题与标签" onClose={() => setEditing(undefined)}>
      <form className="grid gap-3 overflow-y-auto p-1" onSubmit={(e) => {
        e.preventDefault();
        if (dirty && title.trim()) void save('save');
      }}>
        <small className="grid gap-1 break-words">
          {editing.messages.filter(m => !m.internal).length} 条消息 · {editing.leaves?.length ?? 1} 个分支
          {editing.createdAtMs != null && <span>创建于 {new Date(editing.createdAtMs).toLocaleString()}</span>}
          {editing.updatedAtMs != null && <span>更新于 {new Date(editing.updatedAtMs).toLocaleString()}</span>}
          {editing.messages.some(m => m.model) && <span>模型 · {[...new Set(editing.messages.map(m => m.model).filter(Boolean))].join('、')}</span>}
          {!!pinnedLabels.length && <span>本机固定引用 · {pinnedLabels.join('、')}</span>}
          {editing.messages.some(m => m.missingImage) && <span>有附图不可用</span>}
          {editing.messages.some(m => m.images?.length) && <span>附图共 {editing.messages.reduce((n,m) => n + (m.images?.length ?? 0), 0)} 张，导出仅保留标记</span>}
        </small>
        {(editing.readOnly || session.readOnly) && <small>此会话仅供查看。</small>}
        <fieldset disabled={busy || editing.readOnly || session.readOnly} className="grid min-w-0 gap-3">
        <label className="grid gap-1">
          {editing.customTitle ? '手动标题' : '默认标题'}
          <input required maxLength={80} aria-label="对话标题" className="rounded border bg-transparent p-2"
            value={title} onChange={e => setTitle(e.target.value)} />
        </label>
        {editing.customTitle && (
          <button type="button" className="break-words text-left underline disabled:opacity-50"
            disabled={busy || disabled || stale || dirty} onClick={() => void save('reset')}>
            恢复默认标题「{editing.title || '新对话'}」
          </button>
        )}
        <label className="grid gap-1">
          {editing.customTags ? '手动标签' : '生成标签'}
          <input aria-label="对话标签" placeholder="用逗号分隔标签" className="rounded border bg-transparent p-2"
            value={tags} onChange={e => setTags(e.target.value)} />
        </label>
        {editing.customTitle && editing.customTags ? (
          <small>标题和标签都已手动设置。恢复默认标题后可重新生成标题。</small>
        ) : !titleEnabled ? <small>{sceneOff('title')}</small> : destination ? (
          <button type="button" className="justify-self-start rounded-xl border px-3 py-2 disabled:opacity-50"
            disabled={disabled || stale || busy || dirty} onClick={() => void save('generate')}>
            重新生成{fields} · {titleModel ?? destination.model}
          </button>
        ) : <small>如需生成标题或标签，请先在设置中配置标题模型。</small>}
        </fieldset>
        {stale && <span role="alert">其他设备更新了这条对话。请复制要保留的输入，关闭后重新打开。</span>}
        {error && <span role="alert">{error}</span>}
        <div className="flex items-center justify-end gap-4">
          {busy && <span role="status">正在处理…</span>}
          <button type="button" onClick={() => setEditing(undefined)}>{busy ? '关闭' : '取消'}</button>
          <button disabled={editing.readOnly || session.readOnly || disabled || stale || busy || !dirty || !title.trim()}
            className="rounded-xl bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)] disabled:opacity-50">保存</button>
        </div>
      </form>
    </ReferenceDialog>
  );
}
