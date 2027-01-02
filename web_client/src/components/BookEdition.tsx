import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { ApiError, checkUploadSize } from '../api/client';
import { availableUploads, UploadTask, type Transfer, type UploadRecord } from '../api/uploadTasks';
import { fileAmount, uploadEstimate } from '../api/shelfImports';
import { TransferRate } from '../api/uploadScheduler';
import type { CloudBook } from '../api/types';
import { shelfAccept, shelfPercent } from '../utils/shelf';
import { pill, primary, ShelfDialog, shelfError } from './ShelfDialogs';

type Preview =
  | { relation: 'same' | 'repair' }
  | { relation: 'duplicate'; otherTitle: string }
  | { relation: 'new'; compatible: boolean; annotationCount: number; noteCount: number };

function size(bytes?: number | null) {
  return bytes == null ? '大小未知' : bytes.toLocaleString() + ' 字节';
}

function format(name: string, importing = false) {
  const lower = name.toLowerCase();
  if (importing && lower.endsWith('.txt')) return 'TXT 转 EPUB';
  if (lower.endsWith('.fb2.zip')) return 'FB2.ZIP';
  return lower.split('.').pop()?.toUpperCase();
}

export function BookEdition({
  book,
  close,
  done,
}: {
  book: CloudBook;
  close: () => void;
  done: (message: string) => void;
}) {
  const client = useQueryClient();
  const task = useRef<UploadTask | undefined>(undefined);
  const [transfer, setTransfer] = useState<Transfer>();
  const [speed, setSpeed] = useState(0);
  const [paused, setPaused] = useState(false);
  const [pending, setPending] = useState<UploadRecord[]>([]);
  const [confirming, setConfirming] = useState(false);
  const [file, setFile] = useState<File>();
  const [preview, setPreview] = useState<Preview>();
  const [copyProgress, setProgress] = useState(false);
  const [copyNotes, setNotes] = useState(false);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const active = useRef(false);
  const upload = useRef<AbortController | undefined>(undefined);

  useEffect(() => {
    active.current = true;
    let mounted = true;
    void availableUploads()
      .then((items) => {
        if (mounted)
          setPending(
            items.filter(
              (record) =>
                record.target.purpose === 'edition' &&
                record.target.bookKey === book.bookKey &&
                record.target.bookVersion === book.serverSeq,
            ),
          );
      })
      .catch(() => {
        if (mounted) setError('暂时无法核对云端的新版上传，请联网后重试。');
      });
    return () => {
      mounted = false;
      active.current = false;
      upload.current?.abort();
      void task.current?.discard();
    };
  }, [book.bookKey, book.serverSeq]);

  function failed(e: unknown) {
    if (e instanceof ApiError && e.code === 'invalid_edition')
      setError('无法读取新版，请检查文件是否完整、格式是否受支持。');
    else if (e instanceof ApiError && (e.code === 'expired_edition' || e.code === 'upload_not_found'))
      setError('预览已失效，请重新选择文件。');
    else if (e instanceof ApiError && ['chunk_conflict', 'upload_in_use'].includes(e.code))
      setError(shelfError(e));
    else if (e instanceof ApiError && e.status === 409)
      setError('书籍、笔记或目标版本已变化，请关闭详情后重新核对。');
    else setError(shelfError(e));
    for (const key of ['books', 'book', 'notes']) void client.invalidateQueries({ queryKey: [key] });
  }

  async function inspect(selected: File, resume = false) {
    if (upload.current) return;
    const controller = new AbortController();
    upload.current = controller;
    setFile(selected);
    setPreview(undefined);
    setProgress(false);
    setNotes(false);
    setBusy(true);
    setTransfer(undefined);
    setSpeed(0);
    setPaused(false);
    setConfirming(false);
    setError('');
    try {
      checkUploadSize(selected);
      const previous = task.current;
      const sameUpload =
        previous &&
        !previous.expired &&
        !preview &&
        previous.record.fileName === selected.name &&
        previous.record.sizeBytes === selected.size &&
        previous.record.target.purpose === 'edition' &&
        previous.record.target.bookVersion === book.serverSeq;
      if ((!resume && !sameUpload) || !task.current || task.current.expired) {
        void task.current?.discard();
        const saved = (await availableUploads()).find(
          (r) =>
            r.fileName === selected.name &&
            r.sizeBytes === selected.size &&
            r.target.purpose === 'edition' &&
            r.target.bookKey === book.bookKey &&
            r.target.bookVersion === book.serverSeq,
        );
        if (!active.current || controller.signal.aborted) return;
        task.current = new UploadTask(
          selected,
          {
            purpose: 'edition',
            bookKey: book.bookKey,
            bookVersion: book.serverSeq,
          },
          undefined,
          saved,
        );
      }
      const rate = new TransferRate();
      let transferred = 0;
      const result = await task.current.send(selected, controller.signal, (progress) => {
        if (controller.signal.aborted) return;
        if (progress.phase === 'uploading') {
          setSpeed(rate.update(progress.transferred - transferred) / 1_000_000);
          transferred = progress.transferred;
        }
        setTransfer(progress);
      });
      if (!active.current || controller.signal.aborted) return;
      if (result.state === 'completed') {
        task.current = undefined;
        done('上次确认的操作已完成，请在书架核对。');
      } else {
        setPreview(result.result as Preview);
      }
    } catch (e) {
      if (active.current && !controller.signal.aborted) {
        if (e instanceof ApiError && e.code === 'chunk_conflict') {
          task.current?.abandon();
          task.current = undefined;
          setError('所选文件与已接收的内容不同。请重新选择原文件。');
        } else failed(e);
      }
    } finally {
      if (upload.current === controller) {
        upload.current = undefined;
        setBusy(false);
      }
    }
  }

  async function save() {
    if (
      !task.current ||
      !preview ||
      busy ||
      upload.current ||
      (preview.relation !== 'new' && preview.relation !== 'repair')
    )
      return;
    const controller = new AbortController();
    upload.current = controller;
    setBusy(true);
    setConfirming(true);
    setError('');
    try {
      await task.current.confirm(
        preview.relation === 'repair' ? { relation: 'repair' } : { relation: 'new', copyProgress, copyNotes },
        controller.signal,
      );
      task.current = undefined;
      if (active.current)
        done(
          preview.relation === 'repair'
            ? '已补齐原件，保留原进度和笔记。'
            : '新版已另存，旧书及其记录均已保留。',
        );
    } catch (e) {
      if (active.current && !controller.signal.aborted) {
        if (task.current?.expired || (e instanceof ApiError && [400, 404, 409].includes(e.status))) {
          setPreview(undefined);
          setConfirming(false);
          failed(e);
        } else if (e instanceof ApiError && e.status === 507) {
          setError('服务器暂时无法保存。请检查存储空间和写入权限后重试，无需重新上传。');
        } else {
          setError('暂时无法确认保存结果，请重试核对。');
        }
      }
    } finally {
      upload.current = undefined;
      setBusy(false);
    }
  }

  return (
    <ShelfDialog title="另存新版" close={close} busy={busy && !!preview}>
      {!preview && !globalThis.crypto?.subtle && (
        <p className="mb-2 text-sm">另存新版需要校验分块，请使用 HTTPS 或本机地址打开书库。</p>
      )}
      {!preview && file && transfer && (busy || paused) && (
        <div className="mb-3 flex flex-wrap items-center gap-2">
          {transfer.phase === 'checking' && (
            <span className="text-xs">
              正在核对原件 {Math.floor(((transfer.checked ?? 0) / file.size) * 100)}%
            </span>
          )}
          <progress
            aria-label="新版上传进度"
            value={paused ? transfer.received : transfer.sent}
            aria-valuetext={'已发送 ' + fileAmount(transfer.sent) + '，已接收 ' + fileAmount(transfer.received)}
            max={file.size}
            className="min-w-0 flex-1 accent-[var(--anx-primary)]"
          />
          {paused ? (
            <button className={pill} disabled={busy} onClick={() => void inspect(file, true)}>
              继续上传
            </button>
          ) : (
            transfer.phase !== 'processing' && (
              <button
                className={pill}
                onClick={() => {
                  setPaused(true);
                  upload.current?.abort();
                }}
              >
                暂停
              </button>
            )
          )}
          <button className={pill} onClick={close}>
            取消
          </button>
          {transfer.phase === 'uploading' && !paused && (
            <span className="w-full text-xs">
              {transfer.sent === file.size && transfer.received < file.size
                ? '已发送，等待云端接收确认'
                : uploadEstimate(file.size - transfer.sent, speed)}
            </span>
          )}
        </div>
      )}
      <fieldset disabled={busy} className="min-w-0 space-y-3 [overflow-wrap:anywhere]">
        <p>
          旧书《{book.title}》 ·{' '}
          {book.convertedFromTxt ? 'TXT 转 EPUB' : format(book.filePath) || book.format.toUpperCase()} ·{' '}
          {book.hasFile ? size(book.fileSizeBytes) : '缺原件'}
        </p>
        <p>选择文件后上传到当前书库预览，10 分钟内有效。确认前不会新增书籍。</p>
        {!file &&
          pending.map((item) => (
            <p key={item.id} className="text-xs">
              云端已有 {item.fileName} · 已接收 {size(item.receivedBytes)} / {size(item.sizeBytes)}
              {item.state === 'processing' ? ' · 正在整理' : ' · 重选原文件后可继续核对'}
            </p>
          ))}
        <label className={pill + ' cursor-pointer'}>
          {file ? '重新选择文件' : '选择新版文件'}
          <input
            type="file"
            className="sr-only"
            aria-label="选择新版文件"
            disabled={confirming}
            accept={shelfAccept.book}
            onChange={(e) => {
              const selected = e.target.files?.[0];
              e.target.value = '';
              if (selected) void inspect(selected);
            }}
          />
        </label>
        {file && (
          <p>
            所选文件《{file.name}》 · {format(file.name, true)} · {size(file.size)}
          </p>
        )}
        {busy && (
          <p role="status">
            {preview
              ? '正在保存…'
              : transfer?.phase === 'processing'
                ? '已接收，正在准备预览…'
                : '正在上传并核对文件…'}
          </p>
        )}
        {paused && <p role="status">已暂停，关闭预览会取消这次上传。</p>}
        {error && <p role="alert">{error}</p>}
        {error && file && !preview && task.current && !task.current.expired && (
          <button className={pill} onClick={() => void inspect(file, true)}>
            重试上传
          </button>
        )}
        {preview?.relation === 'same' && (
          <p>文件与旧书相同，无需另存。{!book.hasFile && '请确认原件格式和文件扩展名。'}</p>
        )}
        {preview?.relation === 'duplicate' && (
          <p>书库或回收站中已有《{preview.otherTitle}》，不会重复导入或合并记录。</p>
        )}
        {preview?.relation === 'repair' && (
          <>
            <p>文件与缺失的原件相同，可直接补回，保留进度和笔记。</p>
            <button className={primary} onClick={save}>
              {confirming && !busy ? '重试核对' : '补回原件'}
            </button>
          </>
        )}
        {preview?.relation === 'new' && (
          <>
            <p>
              文件内容不同。保留旧书，另存《{book.title}
              （新版）》，沿用书目信息、封面和文件夹。阅读时长、标签和会话留在旧书。
            </p>
            <p>
              旧书已读 {shelfPercent(book)}%，共 {preview.noteCount} 条笔记与想法，其中{' '}
              {preview.annotationCount} 条批注或书签。
            </p>
            {preview.compatible ? (
              <>
                <p>
                  文件格式相同，章节或页码仍可能变化。请核对新版位置。仅复制云库已确认保存的记录。
                </p>
                <label className="flex min-h-10 items-center gap-2">
                  <input
                    type="checkbox"
                    disabled={confirming}
                    checked={copyProgress}
                    onChange={(e) => setProgress(e.target.checked)}
                  />
                  复制阅读进度
                </label>
                <label className="flex min-h-10 items-center gap-2">
                  <input
                    type="checkbox"
                    disabled={confirming || !preview.noteCount}
                    checked={copyNotes}
                    onChange={(e) => setNotes(e.target.checked)}
                  />
                  复制笔记、想法和书签
                </label>
              </>
            ) : (
              <p>格式或分章方式改变，新版从头阅读，进度和笔记只保留在旧书。</p>
            )}
            <button className={primary} onClick={save}>
              {confirming && !busy ? '重试核对' : '保留旧书并另存新版'}
            </button>
          </>
        )}
      </fieldset>
    </ShelfDialog>
  );
}
