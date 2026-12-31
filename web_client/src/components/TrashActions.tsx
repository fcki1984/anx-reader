import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import type { CloudBook } from '../api/types';
import { notify } from './Notifications';
import { ShelfDialog, pill, primary, shelfError } from './ShelfDialogs';

type Action = 'trash' | 'restore' | 'expire';
export type TrashSelection = { books: CloudBook[]; action: Action };
type Versions = Record<string, string>;
const label = { trash: '移至回收站', restore: '恢复到书架', expire: '永久删除' };

export function TrashActions({
  selection: { books, action },
  close,
  done,
}: {
  selection: TrashSelection;
  close: () => void;
  done: () => void;
}) {
  const client = useQueryClient();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [library] = useState(() => libraryStorageKey('trash'));
  async function submit(action: Action, versions: Versions, undo = false) {
    if (library !== libraryStorageKey('trash')) return;
    if (!undo) setBusy(true);
    try {
      const result = await requestJson<{ versions: Versions; skipped: number }>('/api/books/trash', {
        method: 'POST',
        body: JSON.stringify({ action, books: versions }),
      });
      if (library !== libraryStorageKey('trash')) return;
      if (!undo) done();
      const n = Object.keys(result.versions).length;
      const text =
        label[action] + ' ' + n + ' 本' + (result.skipped ? '，跳过已变动的 ' + result.skipped + ' 本' : '');
      notify(
        text,
        action === 'trash' && n
          ? {
              label: '撤销',
              duration: 8000,
              onClick: () => void submit('restore', result.versions, true),
            }
          : undefined,
      );
    } catch (e) {
      if (undo) notify('未能撤销，请到回收站核对。');
      else setError(shelfError(e));
    } finally {
      if (!undo) setBusy(false);
      for (const key of ['books', 'book', 'notes', 'statistics', 'globalSearch', 'groups'])
        void client.invalidateQueries({ queryKey: [key] });
    }
  }

  return (
    <ShelfDialog title={label[action] + ' ' + books.length + ' 本'} close={close} busy={busy}>
      <p>
        {action === 'expire'
          ? '所有联网设备同步后都无法再从回收站恢复这些书。笔记、独立单机库、备份和共用原件会保留。另一端已恢复的书会跳过。'
          : action === 'trash'
            ? '所有联网设备同步后都会移除这些书，30 天内可在回收站恢复。'
            : '将恢复所选书目、进度和笔记。'}
        {action === 'restore' && books.some((b) => !b.hasFile) && '缺少原件的书需补齐后才能阅读。'}
      </p>
      <ol className="my-3 max-h-[45dvh] list-decimal overflow-y-auto pl-6">
        {books.map((book) => (
          <li key={book.bookKey} className="py-1 [overflow-wrap:anywhere]">
            {book.title}{' '}
            <small className="opacity-70">
              {book.author?.trim() && book.author + ' · '}{book.format.toUpperCase()}
            </small>
          </li>
        ))}
      </ol>
      {error && <p role="alert">{error}</p>}
      <div className="mt-3 flex flex-wrap justify-end gap-2">
        <button className={pill} disabled={busy} onClick={close}>
          取消
        </button>
        <button
          className={primary}
          disabled={busy}
          onClick={() =>
            void submit(action, Object.fromEntries(books.map((book) => [book.bookKey, book.deleteHlc ?? ''])))
          }
        >
          确认{label[action]} {books.length} 本
        </button>
      </div>
    </ShelfDialog>
  );
}
