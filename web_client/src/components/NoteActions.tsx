import { useState } from 'react';
import { ApiError, requestJson } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { matchNoteFile } from '../utils/notesExport';
import { pill, primary, ShelfDialog } from './ShelfDialogs';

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
  const [preview, setPreview] = useState<ReturnType<typeof matchNoteFile>>();
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const [confirmed, setConfirmed] = useState(false);
  const pending = notes.some((n) => n.bookKey === bookKey && n.pendingId);
  async function read(file: File) {
    if (!target) return;
    setPreview(undefined);
    setConfirmed(false);
    setMessage('');
    setBusy(true);
    try {
      setPreview(matchNoteFile(await file.text(), target));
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
    if (!target || !preview || pending || (!preview.exact && !confirmed)) return;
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
          }),
        },
      );
      complete(
        '导入完成，新增 ' +
          result.added +
          ' 条，更新 ' +
          result.updated +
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
          <p>请等这本书的本地笔记完成同步。</p>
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
            <p>
              文件中有 {preview.notes.length} 条笔记。{preview.exact && '文件指纹匹配。'}
            </p>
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
