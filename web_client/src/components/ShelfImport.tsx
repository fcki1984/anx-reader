import { useRef, useState, useSyncExternalStore } from 'react';
import { Upload, X } from 'lucide-react';
import { useQueryClient } from '@tanstack/react-query';
import type { CloudBook } from '../api/types';
import { canPause, fileAmount, inProgress, shelfImports, uploadEstimate, type ImportRow } from '../api/shelfImports';
import { root, shelfAccept, shelfViews, type ShelfView } from '../utils/shelf';
import { finishImportReport, useImportReport } from './ImportReport';
import { pill, primary, shelfError } from './ShelfDialogs';

function stateOf(row: ImportRow) {
  switch (row.phase) {
    case 'queued':
      return '等待上传';
    case 'checking':
      return '正在核对原件' + (row.checked ? ' ' + Math.floor((row.checked / row.size) * 100) + '%' : '');
    case 'processing':
      return row.received === row.size ? '已接收，正在整理' : '已发送，等待入库确认';
    case 'paused':
      return '已暂停';
    case 'uploading':
      if (row.sent === row.size && row.received < row.size) return '已发送，等待云端接收确认';
      return fileAmount(row.sent) + ' / ' + fileAmount(row.size);
    case 'imported':
      return '已入库';
    default:
      return row.reason;
  }
}

function choose(row: ImportRow, selected: (file: File) => void) {
  return (
    <label className={pill + ' relative cursor-pointer focus-within:ring-2'}>
      {row.phase === 'select' ? '重新选择原文件' : '重新选文件'}
      <input
        type="file"
        className="absolute inset-0 w-full cursor-pointer opacity-0"
        aria-label={'重新选择 ' + row.name}
        accept={row.accept ?? shelfAccept[row.view]}
        onChange={(e) => {
          const file = e.target.files?.[0];
          if (file) selected(file);
          e.target.value = '';
        }}
      />
    </label>
  );
}

export function useShelfImport(
  view: ShelfView,
  destination: string,
  folder: string,
  books: CloudBook[],
  disabled: boolean,
  folderCreatedAt?: string | null,
  cabinetPath?: string,
) {
  const client = useQueryClient();
  const fileInput = useRef<HTMLInputElement>(null);
  const [expanded, setExpanded] = useState(true);
  const [lookup, setLookup] = useState<'idle' | 'checking' | 'checked'>('idle');
  const report = useImportReport('shelf');
  const queue = shelfImports(client, (value) => finishImportReport(client, 'shelf', value), shelfError);
  const { rows, batch, speed, summary, lookupError } = useSyncExternalStore(
    queue.subscribe,
    queue.getSnapshot,
  );
  const current = rows.filter((row) => row.batch === batch && batch > 0);
  const failures = rows.filter((row) => row.phase === 'failed');
  const retryable = failures.filter((row) => !row.folderChanged && row.file);
  const pending = rows.filter((row) => row.phase === 'select');
  const active = current.filter(inProgress);
  const transmitting = current.filter(canPause);
  const queued = transmitting.filter((row) => row.phase === 'queued').length;
  const paused = current.filter((row) => row.phase === 'paused');
  const processing = current.filter((row) => row.phase === 'processing');
  const total = current.reduce((sum, row) => sum + row.size, 0);
  const received = current.reduce((sum, row) => sum + row.received, 0);
  const sent = current.reduce((sum, row) => sum + row.sent, 0);
  const remaining = transmitting.reduce((sum, row) => sum + row.size - row.sent, 0);
  const awaitingReceipt = remaining === 0 && transmitting.some((row) => row.received < row.size);
  const ready = current.filter((row) => row.phase === 'imported' || row.phase === 'repaired').length;
  const percent = total ? Math.floor((100 * sent) / total) : 0;
  const destinations = new Set(current.map((row) => shelfViews[row.view] + ' · ' + row.folder));

  async function checkUploads() {
    setLookup('checking');
    await queue.refreshUploads();
    setLookup('checked');
  }

  function upload(
    input: FileList,
    target?: { groupKey: string; name: string; createTimeIso?: string | null; cabinetPath?: string },
  ) {
    if (disabled) return;
    const groupKey = target?.groupKey ?? destination;
    queue.add(
      Array.from(input),
      {
        view,
        destination: groupKey,
        cabinetPath: target ? target.cabinetPath : cabinetPath,
        groupCreatedAt:
          groupKey === root ? undefined : ((target ? target.createTimeIso : folderCreatedAt) ?? ''),
        folder: target?.name ?? folder,
      },
      books,
    );
  }

  const button = (
    <>
      <button disabled={disabled} className={primary} onClick={() => fileInput.current?.click()}>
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
      {!globalThis.crypto?.subtle && (
        <p className="mb-2 text-sm">使用 HTTPS 或本机地址可并发分块上传。当前连接只能整本上传小于 32 MiB 的文件。</p>
      )}
      {!!active.length && (
        <section
          className="anx-panel mb-3 space-y-2 px-4 py-3 [overflow-wrap:anywhere]"
          aria-label="导入进度"
        >
          <div className="text-xs opacity-75">
            {destinations.size === 1 ? '导入到' + [...destinations][0] : '导入到多个文件夹'}
          </div>
          <div className="flex flex-wrap items-center justify-between gap-2">
            <strong role="status">
              {awaitingReceipt
                ? '已发送，等待云端接收确认'
                : transmitting.length
                ? '正在上传 ' + (transmitting.length - queued) + ' 本'
                : processing.length
                  ? '正在整理 ' + processing.length + ' 本'
                  : '已暂停'}
              {queued > 0 && ' · 等待 ' + queued + ' 本'}
            </strong>
            <span className="font-medium text-[var(--anx-primary)]">
              {speed > 0 && remaining > 0 && uploadEstimate(remaining, speed) + ' · '}
              {percent}%
            </span>
          </div>
          <progress
            aria-label="上传进度"
            value={sent}
            max={total || 1}
            aria-valuetext={'已发送 ' + fileAmount(sent) + '，已接收 ' + fileAmount(received)}
            className="block h-2 w-full accent-[var(--anx-primary)]"
          />
          <div className="flex flex-wrap justify-between gap-1 text-xs opacity-80">
            <span>
              已接收 {fileAmount(received)} / {fileAmount(total)}
            </span>
            <span>
              已入库 {ready} / {current.length}
            </span>
          </div>
          {expanded && (
            <ol className="max-h-64 divide-y divide-[var(--anx-outline-variant)] overflow-auto text-xs">
              {current.map((row) => (
                <li key={row.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
                  <span className="min-w-0 flex-1">
                    {row.name}
                    {destinations.size > 1 && (
                      <span className="block opacity-70">
                        {shelfViews[row.view]} / {row.folder}
                      </span>
                    )}
                  </span>
                  <span className="text-[var(--anx-primary)]">{stateOf(row)}</span>
                  {current.length > 1 && (canPause(row) || row.phase === 'paused') && (
                    <div className="flex gap-2">
                      {canPause(row) ? (
                        <button
                          className="min-h-9"
                          aria-label={'暂停 ' + row.name}
                          onClick={() => queue.pause([row])}
                        >
                          暂停
                        </button>
                      ) : (
                        <button
                          className="min-h-9"
                          aria-label={'继续 ' + row.name}
                          onClick={() => queue.resume([row])}
                        >
                          继续
                        </button>
                      )}
                      <button
                        className="min-h-9 px-1"
                        aria-label={'取消 ' + row.name}
                        onClick={() => queue.cancel([row])}
                      >
                        <X size={15} />
                      </button>
                    </div>
                  )}
                </li>
              ))}
            </ol>
          )}
          <div className="flex flex-wrap items-center gap-2">
            <button
              aria-expanded={expanded}
              className="mr-auto min-h-10 text-[var(--anx-primary)]"
              onClick={() => setExpanded(!expanded)}
            >
              {expanded ? '收起明细' : '显示明细'}
            </button>
            {!!transmitting.length && (
              <button className={pill} onClick={() => queue.pause(transmitting)}>
                暂停
              </button>
            )}
            {!!paused.length && (
              <button className={pill} onClick={() => queue.resume(paused)}>
                继续上传
              </button>
            )}
            {!!(transmitting.length || paused.length) && (
              <button className={pill} onClick={() => queue.cancel([...transmitting, ...paused])}>
                取消上传
              </button>
            )}
          </div>
          <p className="text-xs opacity-75">
            切换页面后可回书架查看。已收分块在云端保留 24 小时，换浏览器后需重新选择原文件。
            {!!processing.length && '已发送的文件将继续整理。'}
          </p>
        </section>
      )}
      {summary && (
        <section
          aria-label="本批导入结果"
          className="anx-panel mb-3 flex flex-wrap items-center gap-2 px-4 py-2"
        >
          <span className="min-w-0 flex-1 text-[13px]">{summary}</span>
          <button
            aria-label="查看本批结果"
            className="min-h-10 text-[var(--anx-primary)]"
            onClick={report.showLast}
          >
            查看结果
          </button>
          <button aria-label="收起本批结果" className="min-h-10 px-2" onClick={() => queue.dismissSummary()}>
            <X size={16} />
          </button>
        </section>
      )}
      {lookupError && (
        <section className="anx-panel mb-3 flex flex-wrap items-center gap-2 p-3" role="alert">
          {lookupError}
          <button className={pill} disabled={lookup === 'checking'} onClick={() => void checkUploads()}>
            重新核对
          </button>
        </section>
      )}
      {!!pending.length && (
        <section className="anx-panel mb-3 space-y-2 p-3" aria-label="待续传清单">
          <div className="flex flex-wrap items-center gap-2">
            <strong>云端有 {pending.length} 本待处理</strong>
            <button className={pill} disabled={lookup === 'checking'} onClick={() => void checkUploads()}>
              核对云端任务
            </button>
            {report.cloudResults}
          </div>
          <p className="text-xs">重新选择原文件后会核对已收分块，只上传缺少的部分。过期后需要重新上传。</p>
          <ol className="max-h-64 overflow-auto text-xs [overflow-wrap:anywhere]">
            {pending.map((row) => (
              <li key={row.id} className="flex flex-wrap items-center gap-2 py-1">
                <span className="min-w-0 flex-1">
                  {row.name} · {shelfViews[row.view]} / {row.folder}
                  <span className="block opacity-75">
                    已接收 {fileAmount(row.received)} / {fileAmount(row.size)}
                    {row.task?.record.state === 'processing' && ' · 正在整理，请稍后核对结果'}
                    {row.task?.record.state === 'blocked' && ' · 云端保存中断'}
                    {row.task?.record.expiresAtMs &&
                      ' · ' + new Date(row.task.record.expiresAtMs).toLocaleString() + ' 到期'}
                  </span>
                </span>
                {row.task?.record.state !== 'processing' && (
                  <>
                    {choose(row, (file) => queue.retry([row], file))}
                    <button className={pill} onClick={() => queue.cancel([row])}>
                      取消云端任务
                    </button>
                  </>
                )}
              </li>
            ))}
          </ol>
        </section>
      )}
      {!!failures.length && (
        <section className="anx-panel mb-3 space-y-2 p-3" aria-label="导入失败清单">
          <div className="flex flex-wrap items-center gap-2">
            <strong className="min-w-0 flex-1">{failures.length} 本未导入</strong>
            {!!retryable.length && (
              <button className={pill} onClick={() => queue.retry(retryable)}>
                重试失败项
              </button>
            )}
            <button
              aria-label="关闭失败清单"
              className="min-h-10 px-2"
              onClick={() => queue.cancel(failures)}
            >
              <X size={16} />
            </button>
          </div>
          {!!retryable.length && (
            <p className="text-xs">重试会放回原书架和文件夹。刷新后需要重新选择原文件。</p>
          )}
          <ol className="max-h-64 list-inside list-decimal overflow-auto text-xs leading-6 [overflow-wrap:anywhere]">
            {failures.map((item) => (
              <li key={item.id} className="border-t border-[var(--anx-outline-variant)] py-2">
                {item.name} · {shelfViews[item.view]} / {item.folder} · {item.reason}
                {!item.folderChanged && (
                  <div className="mt-1 flex flex-wrap gap-2">
                    {item.file && (
                      <button
                        className={pill}
                        aria-label={'重试 ' + item.name}
                        onClick={() => queue.retry([item])}
                      >
                        重试这本
                      </button>
                    )}
                    {choose(item, (file) => queue.retry([item], file))}
                    <button
                      className={pill}
                      aria-label={'移除 ' + item.name}
                      onClick={() => queue.cancel([item])}
                    >
                      移出清单
                    </button>
                  </div>
                )}
              </li>
            ))}
          </ol>
        </section>
      )}
    </>
  );
  const results = (
    <>
      {report.results}
      <button className={pill} disabled={lookup === 'checking'} onClick={() => void checkUploads()}>
        {lookup === 'checking' ? '正在核对…' : '核对云端上传任务'}
      </button>
      {lookup === 'checked' && !lookupError && !pending.length && !active.length && (
        <span className="self-center text-xs opacity-80" role="status">
          暂无其他待处理的书架上传
        </span>
      )}
    </>
  );
  return { button, panel, upload, busy: disabled, results };
}
