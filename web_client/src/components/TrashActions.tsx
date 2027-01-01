import { useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { connectionEpoch } from '../api/cloudConnection';
import { ApiError, libraryStorageKey, requestJson } from '../api/client';
import type { CloudBook } from '../api/types';
import { notify } from './Notifications';
import { ShelfDialog, pill, primary } from './ShelfDialogs';

type Action = 'trash' | 'restore' | 'expire';
export type TrashSelection = { books: CloudBook[]; action: Action };
type Versions = Record<string, string>;
const label = { trash: '移至回收站', restore: '恢复到书架', expire: '永久删除' };

// The server accepts 4 MiB per request. Split the exact JSON representation,
// keeping every original deletion version even if another device intervenes.
export function trashRequests(action: Action, versions: Versions) {
  const maxBytes = 4 * 1024 ** 2;
  const encoder = new TextEncoder();
  const batches: string[] = [];
  const prefix = '{"action":"' + action + '","books":{';
  let entries: string[] = [];
  const empty = prefix.length + 2;
  let bytes = empty;
  for (const [key, version] of Object.entries(versions)) {
    if (!key || !version) throw new Error('书目版本缺失，请刷新后重新选择。');
    const entry = JSON.stringify(key) + ':' + JSON.stringify(version);
    const size = encoder.encode(entry).byteLength;
    if (empty + size > maxBytes) throw new Error('单本书的版本信息超过 4 MiB，无法提交。');
    if (bytes + size + (entries.length ? 1 : 0) > maxBytes) {
      batches.push(prefix + entries.join(',') + '}}');
      entries = [];
      bytes = empty;
    }
    bytes += size + (entries.length ? 1 : 0);
    entries.push(entry);
  }
  if (entries.length) batches.push(prefix + entries.join(',') + '}}');
  return batches;
}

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
  const [epoch] = useState(connectionEpoch);
  const sending = useRef(false);
  const [confirmed, setConfirmed] = useState(0);
  const [uncertain, setUncertain] = useState(false);
  const current = () => library === libraryStorageKey('trash') && epoch === connectionEpoch();
  async function submit(action: Action, versions: Versions, undo = false) {
    if (!current() || sending.current) return;
    let requests: string[];
    try {
      requests = trashRequests(action, versions);
    } catch (e) {
      if (undo) notify('未能撤销，请到回收站核对。');
      else setError((e as Error).message);
      return;
    }
    sending.current = true;
    if (!undo) setBusy(true);
    const changed: Versions = Object.create(null);
    let skipped = 0, count = 0;
    try {
      for (const body of requests) {
        if (!current()) return;
        const result = await requestJson<{ versions: Versions; skipped: number }>('/api/books/trash', {
          method: 'POST', body,
        });
        if (!current()) return;
        // Only the confirmed subset may be undone. Never restore other rows
        // returned by a stale or malformed response.
        const sent: Versions = JSON.parse(body).books;
        const rows = Object.entries(result.versions);
        if (!Number.isInteger(result.skipped) || result.skipped < 0 ||
            rows.length + result.skipped !== Object.keys(sent).length ||
            rows.some(([key, value]) => !Object.hasOwn(sent, key) || !value || typeof value !== 'string'))
          throw new Error('invalid receipt');
        Object.assign(changed, result.versions);
        count += rows.length;
        skipped += result.skipped;
        if (!undo) setConfirmed(count + skipped);
      }
      if (!undo) done();
      notify(label[action] + ' ' + count + ' 本' +
        (skipped ? '，跳过已变动或过期的 ' + skipped + ' 本' : ''),
        action === 'trash' && count ? {
          label: '撤销',
          duration: 8000,
          onClick: () => void submit('restore', changed, true),
        } : undefined);
    } catch (e) {
      if (!current()) return;
      const message = '已确认' + label[action] + ' ' + count + ' 本，跳过 ' + skipped + ' 本。' +
        (e instanceof ApiError && e.status === 413 ? '请求超过服务端大小限制。' : '其余结果未确认。') +
        '已停止后续操作，请关闭并重新核对书架和回收站。';
      if (undo) notify(message);
      else {
        setUncertain(true);
        setError(message);
      }
    } finally {
      sending.current = false;
      if (!undo) setBusy(false);
      if (current()) for (const key of ['books', 'book', 'notes', 'statistics', 'globalSearch', 'groups'])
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
      {busy && <p role="status">已核对 {confirmed} / {books.length} 本</p>}
      {error && <p role="alert">{error}</p>}
      <div className="mt-3 flex flex-wrap justify-end gap-2">
        <button className={pill} disabled={busy} onClick={close}>
          {uncertain ? '关闭' : '取消'}
        </button>
        <button
          className={primary}
          disabled={busy || uncertain}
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
