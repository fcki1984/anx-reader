import { useState } from 'react';
import { requestJson } from '../api/client';
import type { CloudNote, ConflictHead } from '../api/types';
import { useTextDraft } from '../api/useReadingDraft';
import { pill, primary, ShelfDialog } from './ShelfDialogs';

export function NoteConflict({
  note,
  fileSha256,
  close,
  refresh,
}: {
  note: CloudNote;
  fileSha256?: string;
  close: () => void;
  refresh: () => void;
}) {
  const heads = note.conflictHeads ?? [];
  const [draft, setDraft, clear] = useTextDraft(
    note.readerNote ?? '',
    'conflict',
    note.bookKey,
    note.noteKey,
    String(note.serverSeq),
  );
  const [selected, select] = useState<ConflictHead>(),
    [busy, setBusy] = useState(false),
    [error, setError] = useState('');
  async function resolve(keepAll = false) {
    const version = keepAll ? heads.find((h) => h.text != null) : selected;
    if (version?.text === null && !window.confirm('确认采用删除版本？')) return;
    setBusy(true);
    try {
      await requestJson('/api/notes/' + encodeURIComponent(note.noteKey) + '/resolve-conflict', {
        method: 'POST',
        body: JSON.stringify({
          serverSeq: note.serverSeq,
          fileSha256,
          keepAll,
          readerNote: version?.text ?? draft,
          delete: version?.text === null,
          revision: version?.hlc,
        }),
      });
      clear();
      close();
    } catch {
      setError('未能处理，请核对网络、最新版本及关联回复。合并文字仍在此处。');
    } finally {
      setBusy(false);
      refresh();
    }
  }
  return (
    <ShelfDialog title="核对不同版本" close={close} busy={busy}>
      <fieldset className="space-y-3" disabled={busy}>
        {heads.map((h) => (
          <div key={h.hlc} className="rounded-xl bg-[var(--anx-surface)] p-3 [overflow-wrap:anywhere]">
            <small>
              {h.nodeId} · {new Date(h.wallTimeMs).toLocaleString()}
            </small>
            <div className="my-2 whitespace-pre-wrap">{h.text ?? '（已删除）'}</div>
            <button
              className={pill}
              onClick={() => {
                select(h);
                setDraft(h.text ?? '');
              }}
            >
              {h.text === null ? '选择删除版本' : '填入'}
            </button>
          </div>
        ))}
        <label className="block">
          合并后保存
          <textarea
            aria-label="合并后保存"
            className="mt-1 w-full rounded-xl border p-3"
            value={draft}
            rows={3}
            onChange={(e) => {
              select(undefined);
              setDraft(e.target.value);
            }}
          />
        </label>
        {error && <p role="alert">{error}</p>}
        <div className="flex flex-wrap justify-end gap-2">
          {heads.filter((h) => h.text != null).length > 1 && (
            <button className={pill} onClick={() => void resolve(true)}>
              全部保留为独立想法
            </button>
          )}
          <button
            className={primary}
            disabled={!draft.trim() && selected?.text !== null}
            onClick={() => void resolve()}
          >
            {selected?.text === null ? '确认删除' : '确认解决冲突'}
          </button>
        </div>
      </fieldset>
    </ShelfDialog>
  );
}
