import { useState } from 'react';
import { ApiError, requestJson } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import type { CloudBook, CloudNote } from '../api/types';
import { matchNoteFile } from '../utils/notesExport';
import { pill, primary, ShelfDialog } from './ShelfDialogs';

interface ImportPreview extends ReturnType<typeof matchNoteFile> {
  targetVersion: string;
  name: string;
  epoch: number;
  deleted: number;
  unlocated: number;
  recoverable: Array<{ index: number; key: string; version: number }>;
}

interface ActionProps {
  books: Map<string, CloudBook>;
  close: () => void;
  complete: (status: string) => void;
}

function errorMessage(e: unknown) {
  if (e instanceof ApiError && (e.status === 400 || e.status === 409)) return e.message;
  return '无法确认结果，请检查网络并刷新核对。';
}

export function ImportNotes({
  books,
  initial,
  notes,
  latestSeq,
  close,
  complete,
}: ActionProps & {
  initial: string;
  notes: CloudNote[];
  latestSeq: number;
}) {
  const [bookKey, setBook] = useState(initial);
  const target = books.get(bookKey);
  const [preview, setPreview] = useState<ImportPreview>();
  const [restore, setRestore] = useState<Record<string, number>>({});
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const [confirmed, setConfirmed] = useState(false);
  const pending = notes.some((n) => n.bookKey === bookKey && n.pendingId);
  async function read(file: File) {
    if (!target) return;
    setPreview(undefined);
    setConfirmed(false);
    setRestore({});
    setMessage('');
    setBusy(true);
    try {
      const epoch = connectionEpoch();
      const parsed = matchNoteFile(await file.text(), target);
      if (epoch !== connectionEpoch() || !cloudAvailable()) return;
      const result = await requestJson<Pick<ImportPreview, 'deleted' | 'unlocated' | 'recoverable'>>(
        '/api/books/' + encodeURIComponent(bookKey) + '/notes/import-preview',
        {
          method: 'POST',
          body: JSON.stringify({
            book: parsed.book,
            version: parsed.version,
            notes: parsed.notes,
            latestSeq,
            metaHlc: target.metaHlc,
          }),
        },
      );
      if (epoch !== connectionEpoch() || !cloudAvailable()) return;
      setPreview({ ...parsed, ...result, name: file.name, epoch, targetVersion: target.metaHlc });
    } catch (e) {
      setMessage(
        e instanceof Error && !(e instanceof SyntaxError || e instanceof TypeError)
          ? e.message
          : '无法读取笔记 JSON，请检查文件格式。',
      );
    } finally {
      setBusy(false);
    }
  }
  async function submit() {
    if (busy || !target || !preview || pending || (!preview.exact && !confirmed)) return;
    if (
      target.metaHlc !== preview.targetVersion ||
      preview.epoch !== connectionEpoch() ||
      !cloudAvailable()
    ) {
      setMessage('书目或连接已变化，请重新打开导入并核对。');
      return;
    }
    setBusy(true);
    try {
      const result = await requestJson<Record<string, number>>(
        '/api/books/' + encodeURIComponent(bookKey) + '/notes/import',
        {
          method: 'POST',
          body: JSON.stringify({
            book: preview.book,
            version: preview.version,
            notes: preview.notes,
            latestSeq,
            metaHlc: target.metaHlc,
            acceptFuzzy: confirmed,
            restoreMarks: restore,
          }),
        },
      );
      if (preview.epoch !== connectionEpoch() || !cloudAvailable()) return;
      complete(
        '导入完成，新增 ' +
          result.added +
          ' 条，更新 ' +
          result.updated +
          ' 条，恢复带手记标注 ' +
          (result.restored ?? 0) +
          ' 条，重复 ' +
          result.duplicates +
          ' 条，跳过无位置 ' +
          result.unlocated +
          ' 条、已删除 ' +
          result.deleted +
          ' 条。',
      );
    } catch (e) {
      setMessage(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }
  return (
    <ShelfDialog title="导入单书笔记" busy={busy} close={close}>
      <div className="space-y-3">
        <p>仅导入可信的 JSON。相同位置的划线和书签可能更新，已有讨论按楼层去重。导入结果会同步到其他设备。</p>
        <select
          className={pill + ' w-full'}
          aria-label="导入目标书"
          value={bookKey}
          disabled={busy}
          onChange={(e) => {
            setBook(e.target.value);
            setPreview(undefined);
            setMessage('');
          }}
        >
          <option value="">选择要导入的书</option>
          {[...books.values()].map((b) => (
            <option key={b.bookKey} value={b.bookKey}>
              {b.title} · {b.author} · {b.fileMd5?.slice(0, 8) ?? b.format}
            </option>
          ))}
        </select>
        {pending ? (
          <p>这本书有处于撤销期的修改，请先完成或撤销。</p>
        ) : (
          <input
            className="max-w-full"
            type="file"
            accept=".json,application/json"
            aria-label="笔记 JSON"
            disabled={busy || !target}
            key={bookKey}
            onChange={(e) => {
              const f = e.target.files?.[0];
              e.target.value = '';
              if (f) void read(f);
            }}
          />
        )}
        {preview && (
          <>
            <p className="[overflow-wrap:anywhere]">
              {preview.name ? '《' + preview.name + '》' : '文件中'}有 {preview.notes.length} 条笔记。
              {preview.exact && '文件指纹匹配。'}
            </p>
            {preview.unlocated > 0 && <p>缺少有效位置的 {preview.unlocated} 条笔记会跳过。</p>}
            {preview.deleted > 0 && (
              <div className="space-y-2">
                <p>
                  云端已删除 {preview.deleted} 条，默认全部跳过。可恢复其中 {preview.recoverable.length}{' '}
                  条带手记的标注。
                </p>
                {preview.recoverable.length > 0 ? (
                  <p>只恢复下方勾选的标注和手记。已经转为想法的文字会同时保留。</p>
                ) : (
                  <p>仅原书指纹匹配时可选择恢复带手记的高亮和划线。</p>
                )}
                {preview.recoverable.map(({ index, key, version }) => {
                  const n = preview.notes[index];
                  return (
                    <label className="flex items-start gap-2 [overflow-wrap:anywhere]" key={key}>
                      <input
                        type="checkbox"
                        checked={restore[key] === version}
                        disabled={busy}
                        onChange={(e) => {
                          const next = { ...restore };
                          if (e.target.checked) next[key] = version;
                          else delete next[key];
                          setRestore(next);
                        }}
                      />
                      恢复{n.type === 'highlight' ? '高亮' : '划线'} · {n.chapter} · {n.readerNote}
                    </label>
                  );
                })}
              </div>
            )}
            {!preview.exact && (
              <label className="flex items-start gap-2">
                <input type="checkbox" checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />
                只有书名和作者匹配，版本可能不同。我已确认位置有偏差的风险。
              </label>
            )}
          </>
        )}
        {message && <p role="alert">{message}</p>}
        <button
          className={primary}
          onClick={() => void submit()}
          disabled={busy || pending || !preview || (!preview.exact && !confirmed)}
        >
          确认导入
        </button>
      </div>
    </ShelfDialog>
  );
}

export function DeleteSelection({
  books,
  selected,
  close,
  complete,
}: ActionProps & { selected: CloudNote[] }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  async function remove() {
    setBusy(true);
    try {
      const versions = Object.fromEntries(selected.map((n) => [n.noteKey, n.serverSeq]));
      const { deleted } = await requestJson<{ deleted: number }>('/api/notes/delete-selection', {
        method: 'POST',
        body: JSON.stringify({ versions }),
      });
      complete('已删除 ' + deleted + ' 条笔记。');
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }
  return (
    <ShelfDialog title={'删除选中的 ' + selected.length + ' 条笔记？'} busy={busy} close={close}>
      <p>其中包含 {selected.filter((n) => n.replyTo).length} 条回复。操作会同步到其他设备，无法撤销。</p>
      {selected.some((n) => (n.type === 'highlight' || n.type === 'underline') && n.readerNote?.trim()) && (
        <p>选中标注的附带手记也会删除。如需保留手记，请取消选择后单独移除标注。</p>
      )}
      <ul className="my-3 max-h-[45dvh] space-y-2 overflow-auto">
        {selected.map((n) => (
          <li className="[overflow-wrap:anywhere]" key={n.noteKey}>
            {books.get(n.bookKey)?.title} · {n.readerNote || n.content || n.chapter || n.cfi}
          </li>
        ))}
      </ul>
      {error && <p role="alert">{error}</p>}
      <div className="flex justify-end gap-2">
        <button className={pill} disabled={busy} onClick={close}>
          取消
        </button>
        <button className={primary} disabled={busy || !!error} onClick={() => void remove()}>
          确认删除
        </button>
      </div>
    </ShelfDialog>
  );
}
