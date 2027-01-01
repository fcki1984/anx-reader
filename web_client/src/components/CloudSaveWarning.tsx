import { useState, useSyncExternalStore } from 'react';
import { observeSaves, saveIssues, type SaveIssue } from '../api/cloudState';
import { reviewSave } from '../api/webStateApi';
import { ReferenceDialog } from '../reader/ReferenceDialog';

function label(key: string) {
  if (key.startsWith('draft.["ai",')) return '对话草稿';
  if (key.startsWith('draft.["annotation",')) return '想法草稿';
  if (key.startsWith('draft.["pdf-ocr",')) return '识别文字草稿';
  if (key.startsWith('draft.')) return '文字草稿';
  if (key.startsWith('chat-tools-v1.') || key === 'tool-defaults-v1') return '工具权限';
  if (key.startsWith('speech.')) return '朗读设置';
  if (key.startsWith('chat.')) return '对话设置';
  if (key.startsWith('bookChapter.')) return '阅读章节';
  return '云端设置';
}

function HeldEdit({ issue }: { issue: SaveIssue }) {
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');
  async function resolve(retry: boolean) {
    if (!retry && !window.confirm('放弃本页的这项修改并使用云端版本？')) return;
    setBusy(true);
    setMessage('');
    try {
      await reviewSave(issue, retry);
    } catch {
      setMessage('暂时无法核对，请保留此页面，稍后再试。');
    } finally {
      setBusy(false);
    }
  }
  return (
    <section className="space-y-2 border-t border-[var(--anx-outline-variant)] py-3">
      <h4 className="break-all font-semibold">{label(issue.key)}</h4>
      <p>{issue.reason === 'conflict' ? '云端内容有变化，已保留本页修改，未覆盖云端。'
        : issue.reason === 'rejected' ? '服务器未接受这项修改。可复制后调整内容，或重试保存。'
          : '没有收到完整回执，重试前会先核对云端。'}</p>
      {issue.value === null ? <p>本页操作为删除。</p> : (
        <>
          <textarea
            readOnly
            aria-label="本页未保存的内容"
            className="w-full rounded-lg border p-2"
            value={issue.value}
            rows={4}
            onFocus={(event) => event.currentTarget.select()}
          />
          <button type="button" className="underline" onClick={async () => {
            try {
              await navigator.clipboard.writeText(issue.value!);
              setMessage('已复制本页内容。');
            } catch {
              setMessage('请选中上方内容手动复制。');
            }
          }}>复制本页内容</button>
        </>
      )}
      {issue.cloud !== undefined && (
        <details>
          <summary className="cursor-pointer">查看核对时的云端版本</summary>
          {issue.cloud === null ? <p>云端没有这项内容。</p> : (
            <textarea readOnly aria-label="云端版本" className="w-full rounded-lg border p-2" value={issue.cloud} rows={4} />
          )}
        </details>
      )}
      <div className="flex flex-wrap gap-3">
        <button type="button" disabled={busy} className="font-semibold underline" onClick={() => void resolve(true)}>
          {busy ? '正在核对…' : '核对并重试'}
        </button>
        <button type="button" disabled={busy} className="underline" onClick={() => void resolve(false)}>
          放弃本页修改
        </button>
      </div>
      {message && <p role="status">{message}</p>}
    </section>
  );
}

export function CloudSaveWarning() {
  const issues = useSyncExternalStore(observeSaves, saveIssues);
  return issues.length ? <SaveNotice issues={issues} /> : null;
}

function SaveNotice({ issues }: { issues: SaveIssue[] }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <div
        role="alert"
        className="anx-panel fixed inset-x-3 bottom-[calc(5rem+env(safe-area-inset-bottom))] z-[109] mx-auto flex max-w-sm items-center gap-3 p-3 text-sm shadow-lg"
      >
        <span className="flex-1">{issues.length} 项修改未确认保存，请先保留此页面。</span>
        <button type="button" className="shrink-0 font-semibold underline" onClick={() => setOpen(true)}>
          核对修改
        </button>
      </div>
      {open && (
        <ReferenceDialog title="未确认保存的修改" onClose={() => setOpen(false)}>
          <div className="space-y-3 overflow-y-auto p-1">
            <p>以下内容暂存在当前页面。关闭或刷新页面可能丢失，请先复制或核对。</p>
            {issues.map((issue, index) => <HeldEdit key={issue.key + index} issue={issue} />)}
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}
