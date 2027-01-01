import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { ApiError, currentDeviceId, requestJson } from '../api/client';
import { uploadScope } from '../api/uploadTasks';
import type { CloudBook } from '../api/types';
import { toggleKey } from '../utils/shelf';
import { useImportReport } from './ImportReport';
import { pill, primary, shelfError } from './ShelfDialogs';

type Item = {
  name: string;
  size: number;
  status: 'ready' | 'empty' | 'too_large' | 'writing';
  version?: string;
};
type Outcome = { label: string; retryable?: boolean };
const status = {
  ready: '可导入',
  empty: '文件为空',
  too_large: '超过大小限制',
  writing: '文件刚有变化，请稍后重新扫描',
};
function size(bytes: number) {
  if (bytes < 1024) return bytes + ' B';
  if (bytes < 1024 ** 2) return (bytes / 1024).toFixed(1) + ' KiB';
  return (bytes / 1024 ** 2).toFixed(1) + ' MiB';
}

export function ScanImportPanel() {
  const client = useQueryClient();
  const [items, setItems] = useState<Item[]>();
  const [selected, setSelected] = useState<string[]>([]);
  const [outcomes, setOutcomes] = useState(new Map<string, Outcome>());
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const report = useImportReport('scan');
  const device = currentDeviceId();
  const headers = device ? { 'X-Anx-Device': device } : undefined;
  const ready =
    items?.filter(
      (item) => item.version && (!outcomes.has(item.name) || outcomes.get(item.name)?.retryable),
    ) ?? [];
  const failed = ready.filter((item) => outcomes.get(item.name)?.retryable);
  async function scan() {
    setBusy('正在扫描…');
    setError('');
    setSelected([]);
    setItems(undefined);
    setOutcomes(new Map());
    try {
      const result = await requestJson<{ items: Item[] }>('/api/import/scan', { method: 'POST', headers });
      setItems(result.items.sort((a, b) => a.name.localeCompare(b.name, 'zh-Hans', { numeric: true })));
    } catch (e) {
      setError(
        e instanceof ApiError && e.code === 'inbox_unavailable'
          ? '无法读取服务器的 import 文件夹，请检查只读挂载和读取权限后重试。'
          : shelfError(e),
      );
    } finally {
      setBusy('');
    }
  }
  async function submit(rows: Item[]) {
    const library = uploadScope();
    let ok = 0,
      skipped = 0,
      failures = 0;
    const updated = new Map(outcomes);
    for (const [i, item] of rows.entries()) {
      if (library !== uploadScope()) return;
      setBusy('正在导入 ' + (i + 1) + ' / ' + rows.length + ' · ' + item.name);
      try {
        const book = await requestJson<CloudBook & { alreadyExists?: boolean; repaired?: boolean }>(
          '/api/import/selected',
          {
            method: 'POST', headers,
            body: JSON.stringify({ name: item.name, version: item.version }),
          },
        );
        if (book.isDeleted || book.alreadyExists) skipped++;
        else ok++;
        const label = book.isDeleted
          ? '已跳过，请先在回收站恢复'
          : book.alreadyExists
            ? '已跳过重复原件'
            : book.repaired
              ? '已补齐原件，保留原进度和笔记'
              : '已导入「' + (book.format === 'cbz' ? '漫画' : '书籍') + '」';
        updated.set(item.name, { label });
      } catch (e) {
        if (e instanceof ApiError && ['unauthorized', 'device_changed', 'library_changed'].includes(e.code)) {
          setBusy('');
          setError(shelfError(e));
          return;
        }
        failures++;
        const changed = e instanceof ApiError && e.code === 'inbox_changed';
        updated.set(item.name, {
          retryable: !changed,
          label: shelfError(e),
        });
      }
      setOutcomes(new Map(updated));
    }
    setSelected([]);
    setBusy('');
    for (const key of ['books', 'book', 'statistics', 'cloudStorage'])
      void client.invalidateQueries({ queryKey: [key] });
    if (library !== uploadScope()) return;
    report.finish(
      '已导入 ' + ok + ' 本，跳过 ' + skipped + ' 本，失败 ' + failures + ' 本',
      rows.map((item) => item.name + ' · ' + updated.get(item.name)!.label),
    );
  }
  return (
    <section className="anx-panel space-y-3 p-4 text-sm [overflow-wrap:anywhere]">
      <p>将文件放入云库部署目录下的 import 文件夹，传完后再扫描。仅扫描顶层，书籍和漫画按格式归架。</p>
      <p className="text-xs opacity-75">
        支持 EPUB、PDF、MOBI、AZW3、FB2、FB2.ZIP、TXT、Markdown（.md 或 .markdown）和 CBZ。Markdown 按 UTF-8 纯文本阅读。不扫描子目录、链接、隐藏文件、以 ~ 开头的文件和临时下载文件。
        最近两秒有变化的文件请稍后重新扫描。导入需另存原件，TXT 还会生成 EPUB，请留足磁盘空间。
      </p>
      <div className="flex flex-wrap gap-2">
        <button className={pill} disabled={!!busy} onClick={scan}>
          {items ? '重新扫描' : '扫描文件夹'}
        </button>
        {report.results}
        {!!ready.length && (
          <>
            <button
              className={pill}
              disabled={!!busy}
              onClick={() =>
                setSelected(selected.length === ready.length ? [] : ready.map((item) => item.name))
              }
            >
              {selected.length === ready.length ? '取消全选' : '全选可导入文件'}
            </button>
            <button
              className={primary}
              disabled={!!busy || !selected.length}
              onClick={() => submit(ready.filter((item) => selected.includes(item.name)))}
            >
              导入所选 {selected.length} 本
            </button>
          </>
        )}
        {!!failed.length && (
          <button className={pill} disabled={!!busy} onClick={() => submit(failed)}>
            重试失败项
          </button>
        )}
      </div>
      {busy && <p role="status">{busy}</p>}
      {error && <p role="alert">{error}</p>}
      {items && !items.length && <p>未找到支持的文件。子目录、链接、隐藏文件和临时文件会跳过。</p>}
      <div className="divide-y divide-[var(--anx-outline-variant)]">
        {items?.map((row) => {
          const outcome = outcomes.get(row.name);
          const format = row.name.toLowerCase().endsWith('.fb2.zip')
            ? 'FB2.ZIP'
            : row.name.split('.').pop()?.toUpperCase();
          return (
            <div key={row.name} className="flex flex-wrap items-center gap-2 py-3">
              <label className="flex w-full min-w-0 items-center gap-3 sm:w-auto sm:flex-1">
                <input
                  type="checkbox"
                  className="shrink-0"
                  checked={selected.includes(row.name)}
                  disabled={!!busy || !row.version || (!!outcome && !outcome.retryable)}
                  onChange={() => setSelected(toggleKey(selected, row.name))}
                />
                <span>
                  {row.name}
                  <small className="block opacity-75">
                    {format}{Number.isSafeInteger(row.size) && ' · ' + size(row.size)}
                  </small>
                </span>
              </label>
              <span className="min-w-0 flex-1 text-xs sm:flex-none">
                {row.status === 'too_large' && row.size > Number.MAX_SAFE_INTEGER
                  ? '文件过大，网页无法精确核对大小'
                  : outcome?.label ?? status[row.status]}
              </span>
              {outcome?.retryable && (
                <button className={pill} disabled={!!busy} onClick={() => submit([row])}>
                  重试
                </button>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}
