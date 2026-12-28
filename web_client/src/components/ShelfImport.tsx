import { useRef, useState } from 'react';
import { Upload, X } from 'lucide-react';
import { useQueryClient } from '@tanstack/react-query';
import { api, ApiError, libraryStorageKey, type UploadProgress } from '../api/client';
import type { CloudBook } from '../api/types';
import { importError, shelfAccept, shelfViews, type ShelfView } from '../utils/shelf';
import { useImportReport } from './ImportReport';
import { pill, primary, shelfError } from './ShelfDialogs';

type Item = { file: File; destination: string; folder: string; view: ShelfView };
type Failure = Item & { reason: string; folderChanged?: boolean };
type Progress = UploadProgress & { item: Item; index: number; count: number };
function rate(loaded: number, ms: number) {
  return ms > 0 && loaded > 0 ? (loaded / ms / 1000).toFixed(2) + ' MB/s' : '正在连接…';
}
function amount(bytes: number) {
  return bytes < 1000
    ? bytes + ' B'
    : bytes < 1e6
      ? (bytes / 1000).toFixed(1) + ' kB'
      : (bytes / 1e6).toFixed(2) + ' MB';
}
function seconds(ms: number) {
  return (ms / 1000).toFixed(2) + ' 秒';
}

export function useShelfImport(
  view: ShelfView,
  destination: string,
  folder: string,
  books: CloudBook[],
  disabled: boolean,
) {
  const client = useQueryClient();
  const fileInput = useRef<HTMLInputElement>(null);
  const [failures, setFailures] = useState<Failure[]>([]);
  const retryable = failures.filter((item) => !item.folderChanged);
  const [progress, setProgress] = useState<Progress>();
  const report = useImportReport('shelf');
  const busy = disabled || !!progress;
  function upload(input: FileList, target?: { groupKey: string; name: string }) {
    const location = target ? { destination: target.groupKey, folder: target.name } : { destination, folder };
    void submit(Array.from(input, (file) => ({ file, ...location, view })));
  }
  async function submit(files: Item[], retrying: Failure[] = []) {
    if (!files.length || busy) return;
    const library = libraryStorageKey('shelf-import');
    let ok = 0,
      skipped = 0,
      deleted = 0,
      repaired = 0;
    const failed: Failure[] = [];
    const details: string[] = [];
    for (const [index, item] of files.entries()) {
      if (library !== libraryStorageKey('shelf-import')) return;
      const { file, destination, view } = item;
      const prefix = file.name + ' · ' + shelfViews[view] + ' / ' + item.folder + ' · ';
      const reason = importError(file.name, view);
      if (reason) {
        failed.push({ ...item, reason });
        details.push(prefix + reason);
        continue;
      }
      const start = performance.now();
      let uploadMs = 0;
      try {
        const result = await api.importBookFile(file, destination, undefined, (progress) => {
          if (progress.complete) uploadMs = progress.elapsedMs;
          setProgress({ item, index, count: files.length, ...progress });
        });
        let outcome: string;
        if (result.isDeleted) {
          deleted++;
          outcome = '请先在回收站恢复';
        } else if (result.alreadyExists) {
          skipped++;
          outcome = '跳过重复原件';
        } else if (result.repaired || books.some((b) => b.bookKey === result.bookKey && !b.hasFile)) {
          repaired++;
          outcome = '已补齐原件，保留原进度和笔记';
        } else {
          ok++;
          outcome = '已导入';
        }
        const totalMs = performance.now() - start;
        const location =
          result.groupKey && result.groupKey !== destination
            ? file.name + ' · ' + shelfViews[view] + ' · 保留原位置 · '
            : prefix;
        details.push(
          location +
            outcome +
            ' · ' +
            amount(file.size) +
            (uploadMs > 0
              ? ' · 上传 ' +
                seconds(uploadMs) +
                '（' +
                rate(file.size, uploadMs) +
                '）· 等待响应 ' +
                seconds(Math.max(0, totalMs - uploadMs))
              : ' · 共 ' + seconds(totalMs)),
        );
      } catch (e) {
        const folderChanged = e instanceof ApiError && e.code === 'group_changed';
        const reason = folderChanged ? '文件夹已变动，请在目标文件夹重新选择文件导入。' : shelfError(e);
        failed.push({ ...item, reason, folderChanged });
        details.push(prefix + reason);
      }
    }
    setProgress(undefined);
    if (library !== libraryStorageKey('shelf-import')) return;
    const retried = new Set(retrying);
    setFailures((old) => [...old.filter((item) => !retried.has(item)), ...failed]);
    const summary = [
      '已导入 ' + ok + ' 本',
      repaired && '已补齐 ' + repaired + ' 本原件',
      skipped && '跳过重复 ' + skipped + ' 本',
      deleted && deleted + ' 本仍在回收站',
      failed.length && failed.length + ' 本未导入',
    ]
      .filter(Boolean)
      .join('，');
    report.finish(summary, details);
    if (failed.some((item) => item.folderChanged)) void client.invalidateQueries({ queryKey: ['groups'] });
    for (const key of ['books', 'book', 'notes', 'statistics', 'cloudStorage'])
      void client.invalidateQueries({ queryKey: [key] });
  }
  const button = (
    <>
      <button disabled={busy} className={primary} onClick={() => fileInput.current?.click()}>
        <Upload size={16} />
        导入
      </button>
      <input
        ref={fileInput}
        className="hidden"
        type="file"
        multiple
        accept={shelfAccept[view]}
        onChange={(e) => {
          if (e.target.files) upload(e.target.files);
          e.target.value = '';
        }}
      />
    </>
  );
  const panel = (
    <>
      {progress && (
        <section
          role="status"
          className="anx-panel mb-3 space-y-1 px-4 py-3 text-xs [overflow-wrap:anywhere]"
        >
          <p>
            {progress.index + 1} / {progress.count} · {progress.item.file.name}
          </p>
          <progress
            aria-label="上传进度"
            value={progress.loaded}
            max={progress.item.file.size}
            className="w-full accent-[var(--anx-primary)]"
          />
          {progress.complete
            ? '正在整理' + shelfViews[progress.item.view] + '…'
            : '上传中 · ' +
              amount(progress.loaded) +
              ' / ' +
              amount(progress.item.file.size) +
              ' · ' +
              rate(progress.loaded, progress.elapsedMs)}
        </section>
      )}
      {!!failures.length && (
        <section className="anx-panel mb-3 space-y-2 p-3" aria-label="导入失败清单">
          <div className="flex flex-wrap items-center gap-2">
            <strong className="min-w-0 flex-1">{failures.length} 本未导入</strong>
            {!!retryable.length && (
              <button disabled={busy} className={pill} onClick={() => void submit(retryable, retryable)}>
                重试失败项
              </button>
            )}
            <button disabled={busy} aria-label="关闭失败清单" onClick={() => setFailures([])}>
              <X size={16} />
            </button>
          </div>
          {!!retryable.length && (
            <p className="text-xs">重试会放回原书架和文件夹。离开书架或刷新后需要重新选择文件。</p>
          )}
          <ol className="max-h-64 list-inside list-decimal overflow-auto text-xs leading-6 [overflow-wrap:anywhere]">
            {failures.map((item, i) => (
              <li key={i} className="border-t border-[var(--anx-outline-variant)] py-2">
                {item.file.name} · {shelfViews[item.view]} / {item.folder} · {item.reason}
                {!item.folderChanged && (
                  <div className="mt-1 flex flex-wrap gap-2">
                    <button
                      disabled={busy}
                      className={pill}
                      aria-label={'重试 ' + item.file.name}
                      onClick={() => void submit([item], [item])}
                    >
                      重试这本
                    </button>
                    <label className={pill + ' relative cursor-pointer focus-within:ring-2'}>
                      重新选文件
                      <input
                        type="file"
                        disabled={busy}
                        className="absolute inset-0 w-full cursor-pointer opacity-0"
                        aria-label={'重新选择 ' + item.file.name}
                        accept={shelfAccept[item.view]}
                        onChange={(e) => {
                          const file = e.target.files?.[0];
                          if (file) void submit([{ ...item, file }], [item]);
                          e.target.value = '';
                        }}
                      />
                    </label>
                  </div>
                )}
              </li>
            ))}
          </ol>
        </section>
      )}
    </>
  );
  return {
    button,
    panel,
    upload,
    busy,
    results: report.results,
  };
}
